#if os(tvOS)
import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

extension TVLibraryStateTests {
    @MainActor
    func testReceivedFileImportDatesSurviveAnInterruptedScanAndALaterCopy() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let name = UUID().uuidString
        let folder = TVLocalTransferSource.root.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: folder) }
        let roots = ["/\(name)/A", "/\(name)/B"]
        let old = Date(timeIntervalSince1970: 1_420_070_400)
        for root in roots {
            let dir = try TVLocalTransferSource.url(for: root)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("Track.wav")
            try waveFixture().write(to: url)
            try FileManager.default.setAttributes([.creationDate: old, .modificationDate: old], ofItemAtPath: url.path)
        }
        func row(_ path: String) throws -> Song {
            try XCTUnwrap(fixture.library.song(id: TVScanPipelinePolicy.songID(sourceID: source.id, path: path)))
        }
        let before = Date()
        let started = await store.runScan(source: source, lister: InterruptedListing(path: roots[1]), dirs: roots)
        XCTAssertTrue(started)
        guard case .failed = store.scanner.phase else { return XCTFail("The second root should interrupt the scan") }
        let firstDate = try row(roots[0] + "/Track.wav").dateAdded
        XCTAssertEqual(firstDate.timeIntervalSince1970, floor(firstDate.timeIntervalSince1970))
        XCTAssertGreaterThanOrEqual(firstDate.timeIntervalSince1970, floor(before.timeIntervalSince1970))

        // Make the previous completion and this unfinished queue ambiguous at source-store precision.
        let completionSecond = Date(timeIntervalSince1970: floor(firstDate.timeIntervalSince1970))
        try fixture.sources.updateLocalDurably(source.id) { $0.lastScannedAt = completionSecond }
        let current = try XCTUnwrap(fixture.sources.source(id: source.id))
        let checkpoint = fixture.directory.appendingPathComponent("scan-checkpoints/\(TVScanPipelinePolicy.hash32(source.id)).json")
        try FileManager.default.setAttributes([.modificationDate: completionSecond.addingTimeInterval(0.75)], ofItemAtPath: checkpoint.path)
        let untilNextSecond = completionSecond.addingTimeInterval(1).timeIntervalSinceNow
        if untilNextSecond > 0 { try await Task.sleep(for: .seconds(untilNextSecond)) }
        let duringPause = roots[0] + "/DuringPause.wav"
        try waveFixture().write(to: TVLocalTransferSource.url(for: duringPause))
        let resumedStore = fixture.store()
        resumedStore.reload()
        let resumed = await resumedStore.runScan(source: current, lister: TVLocalDirectoryLister(), dirs: roots)
        XCTAssertTrue(resumed)
        XCTAssertEqual(resumedStore.scanner.phase, .done)
        XCTAssertEqual(try row(roots[0] + "/Track.wav").dateAdded, firstDate)
        XCTAssertEqual(try row(roots[1] + "/Track.wav").dateAdded, firstDate)
        XCTAssertEqual(try row(duringPause).dateAdded, firstDate)

        try FileManager.default.copyItem(at: TVLocalTransferSource.url(for: roots[1] + "/Track.wav"),
                                         to: TVLocalTransferSource.url(for: roots[1] + "/Copy.wav"))
        let beforeCopyScan = Date()
        let latest = try XCTUnwrap(fixture.sources.source(id: source.id))
        let rescanned = await resumedStore.runScan(source: latest, lister: TVLocalDirectoryLister(), dirs: roots)
        XCTAssertTrue(rescanned)
        XCTAssertEqual(resumedStore.scanner.phase, .done)
        let copyDate = try row(roots[1] + "/Copy.wav").dateAdded
        XCTAssertEqual(copyDate.timeIntervalSince1970, floor(copyDate.timeIntervalSince1970))
        XCTAssertGreaterThanOrEqual(copyDate.timeIntervalSince1970, floor(beforeCopyScan.timeIntervalSince1970))
        XCTAssertGreaterThan(copyDate, firstDate)
        XCTAssertEqual(try row(roots[1] + "/Track.wav").dateAdded, firstDate)
    }

    @MainActor
    func testReceivedFileFirstSeenAfterTwoDaysGetsTheResumeDate() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let root = "/" + UUID().uuidString
        let directory = try TVLocalTransferSource.url(for: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = await store.runScan(source: source, lister: InterruptedListing(path: root), dirs: [root])
        XCTAssertTrue(started)
        guard case .failed = store.scanner.phase else { return XCTFail("The first directory should interrupt the scan") }

        let checkpoint = fixture.directory.appendingPathComponent("scan-checkpoints/\(TVScanPipelinePolicy.hash32(source.id)).json")
        var saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: checkpoint)) as? [String: Any])
        let old = floor(Date().timeIntervalSinceReferenceDate) - 2 * 86_400
        saved["localImportDate"] = old
        try JSONSerialization.data(withJSONObject: saved).write(to: checkpoint, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceReferenceDate: old + 60)], ofItemAtPath: checkpoint.path)
        let path = root + "/New.wav"
        try waveFixture().write(to: TVLocalTransferSource.url(for: path))
        let before = floor(Date().timeIntervalSince1970)
        let resumed = fixture.store()
        resumed.reload()
        let ran = await resumed.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: [root])
        XCTAssertTrue(ran)
        XCTAssertEqual(resumed.scanner.phase, .done)
        let id = TVScanPipelinePolicy.songID(sourceID: source.id, path: path)
        let added = try XCTUnwrap(fixture.library.song(id: id)).dateAdded.timeIntervalSince1970
        XCTAssertEqual(added, floor(added))
        XCTAssertGreaterThanOrEqual(added, before)
        XCTAssertLessThanOrEqual(added, Date().timeIntervalSince1970)
    }

    /// 整源扫描停在后面的文件夹上,用户单独重扫了前面已经走过的那个、找到新的一首;整源续扫收尾时不能又把它删掉。
    @MainActor
    func testSongFoundByAFolderRescanSurvivesThePausedWholeScan() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let name = UUID().uuidString
        defer { try? FileManager.default.removeItem(at: TVLocalTransferSource.root.appendingPathComponent(name)) }
        let roots = ["/\(name)/A", "/\(name)/B"]
        for root in roots {
            try FileManager.default.createDirectory(at: TVLocalTransferSource.url(for: root), withIntermediateDirectories: true)
            try waveFixture().write(to: TVLocalTransferSource.url(for: root + "/One.wav"))
        }
        func songID(_ path: String) -> String { TVScanPipelinePolicy.songID(sourceID: source.id, path: path) }
        let started = await store.runScan(source: source, lister: InterruptedListing(path: roots[1]), dirs: roots)
        XCTAssertTrue(started)
        guard case .failed = store.scanner.phase else { return XCTFail("The second root should interrupt the scan") }

        let checkpoint = fixture.directory.appendingPathComponent("scan-checkpoints/\(TVScanPipelinePolicy.hash32(source.id)).json")
        let savedAt = try XCTUnwrap(checkpoint.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try waveFixture().write(to: TVLocalTransferSource.url(for: roots[0] + "/Two.wav"))
        let outcome = await store.rescanFolder(
            sourceID: source.id, anchor: LibraryFolderRescanAnchor(songID: songID(roots[0] + "/One.wav"), levelsAbove: 0)
        )
        XCTAssertEqual(outcome, .completed)
        XCTAssertNotNil(fixture.library.song(id: songID(roots[0] + "/Two.wav")))
        let updated = try JSONDecoder().decode(TVStore.ScanCheckpoint.self, from: Data(contentsOf: checkpoint))
        XCTAssertEqual(updated.state.pendingDirectories, [roots[1]])
        // 断点的修改时间决定能不能续扫、算不算同一批导入,不能因为这一笔变新。
        let keptAt = try XCTUnwrap(URL(fileURLWithPath: checkpoint.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        XCTAssertEqual(keptAt.timeIntervalSince1970, savedAt.timeIntervalSince1970, accuracy: 0.01)

        let current = try XCTUnwrap(fixture.sources.source(id: source.id))
        let resumed = await store.runScan(source: current, lister: InterruptedListing(path: roots[0]), dirs: roots)
        XCTAssertTrue(resumed)
        XCTAssertEqual(store.scanner.phase, .done, "The rescanned folder is not listed a second time")
        for path in [roots[0] + "/One.wav", roots[0] + "/Two.wav", roots[1] + "/One.wav"] {
            XCTAssertNotNil(fixture.library.song(id: songID(path)), path)
        }
    }

    /// 停着的只差一个文件夹里面的几层时,用户单独重扫了那个文件夹:续扫只再列它自己一层就收尾,别的都不用再走。
    @MainActor
    func testPausedWholeScanFinishesAfterAFolderRescanCoveredWhatWasLeft() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store()
        store.reload()
        let source = try store.prepareTransferSource()
        let name = UUID().uuidString
        defer { try? FileManager.default.removeItem(at: TVLocalTransferSource.root.appendingPathComponent(name)) }
        let roots = ["/\(name)/A", "/\(name)/B"], later = "/\(name)/B/Later"
        let files = [roots[0] + "/One.wav", roots[1] + "/Two.wav", later + "/Three.wav"]
        for file in files {
            let url = try TVLocalTransferSource.url(for: file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try waveFixture().write(to: url)
        }
        func songID(_ path: String) -> String { TVScanPipelinePolicy.songID(sourceID: source.id, path: path) }
        let started = await store.runScan(source: source, lister: InterruptedListing(path: later), dirs: roots)
        XCTAssertTrue(started)
        guard case .failed = store.scanner.phase else { return XCTFail("The inner folder should interrupt the scan") }

        let outcome = await store.rescanFolder(
            sourceID: source.id, anchor: LibraryFolderRescanAnchor(songID: songID(files[1]), levelsAbove: 0)
        )
        XCTAssertEqual(outcome, .completed)
        let current = try XCTUnwrap(fixture.sources.source(id: source.id))
        let onlyTheFolder = InterruptedListing(path: later, locked: roots[0])
        let resumed = await store.runScan(source: current, lister: onlyTheFolder, dirs: roots)
        XCTAssertTrue(resumed)
        XCTAssertEqual(store.scanner.phase, .done, "Neither the other root nor the inner folder is listed again")
        for file in files { XCTAssertNotNil(fixture.library.song(id: songID(file)), file) }
    }

    /// 读不出内容的 .cue、没有读权限的子文件夹,都只让那里少读一点。扫描停在后面的文件夹上再续完,它们那里的歌一首不少。
    /// 每个文件夹都列到了的那一次照常删掉已经没有的文件;有列不到的,一首都不删。
    @MainActor
    func testSongsBesideAnUnreadableSheetOrInALockedFolderSurviveAResumedScan() async throws {
        for hasLockedFolder in [false, true] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let store = fixture.store()
            store.reload()
            let source = try store.prepareTransferSource()
            let name = UUID().uuidString
            defer { try? FileManager.default.removeItem(at: TVLocalTransferSource.root.appendingPathComponent(name)) }
            // 电视先列完选中的两个,再依次列它们里面的 Inner、Middle、Later。Middle 列完会存断点,那时跳过的 Inner 已经不在待列的里面。
            let roots = ["/\(name)/A", "/\(name)/B"]
            let inner = roots[0] + "/Inner", middle = roots[0] + "/Middle", later = roots[1] + "/Later"
            let files = [roots[0] + "/One.wav", inner + "/Two.wav", middle + "/Four.wav", later + "/Three.wav", later + "/Gone.wav"]
            for file in files {
                let url = try TVLocalTransferSource.url(for: file)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try waveFixture().write(to: url)
            }
            func isInLibrary(_ file: String) -> Bool {
                fixture.library.song(id: TVScanPipelinePolicy.songID(sourceID: source.id, path: file)) != nil
            }
            let complete = await store.runScan(source: source, lister: TVLocalDirectoryLister(), dirs: roots)
            XCTAssertTrue(complete)
            XCTAssertEqual(files.map { isInLibrary($0) }, [true, true, true, true, true])

            // 上次扫完的时间只记到秒,挪早一点,免得和接下来的断点落在同一秒。
            try fixture.sources.updateLocalDurably(source.id) { $0.lastScannedAt = Date().addingTimeInterval(-60) }
            let scanned = try XCTUnwrap(fixture.sources.source(id: source.id))
            try Data("half written".utf8).write(to: TVLocalTransferSource.url(for: roots[0] + "/One.cue"))
            let interrupted = InterruptedListing(path: later, locked: hasLockedFolder ? inner : nil)
            let paused = await store.runScan(source: scanned, lister: interrupted, dirs: roots)
            XCTAssertTrue(paused)
            guard case .failed = store.scanner.phase else { return XCTFail("The last folder should interrupt the scan") }

            try FileManager.default.removeItem(at: TVLocalTransferSource.url(for: files[4]))
            let resumed = await store.runScan(source: scanned, lister: InterruptedListing(path: roots[0]), dirs: roots)
            XCTAssertTrue(resumed)
            XCTAssertEqual(store.scanner.phase, .done, "Only the last folder is left to list")
            XCTAssertEqual(files.map { isInLibrary($0) }, [true, true, true, true, hasLockedFolder])
        }
    }

    /// 录音软件没回填长度的 WAV,文件头里写的是 0 或者最大值:读过标签以后,最后一轨的时长按文件大小算,和手机端一样。
    @MainActor
    func testLastCueTrackOfAWaveWithAWrongHeaderIsMeasuredByFileSize() {
        let last = Song(
            id: "track-8", title: "Sample Track 8", duration: 0, fileFormat: .wav, filePath: "/Music/Sample.wav", sourceID: "source",
            fileSize: 280_955_852, cueSheetPath: "/Music/Sample.cue", cueStartTime: 1_400
        )
        var header = FileMetadataReader.Metadata()
        header.bitRate = 1_411
        for duration in [24_347.0, 0] {
            XCTAssertEqual(TVMetadataEnricher.applying(header, to: last, duration: duration).duration, 192.95, accuracy: 0.1)
        }
    }

    private struct InterruptedListing: TVDirectoryLister {
        let path: String
        /// 没有读权限的子文件夹。
        var locked: String?
        func list(_ directory: String) async throws -> [TVDirEntry] {
            if directory == path { throw CocoaError(.fileReadUnknown) }
            if directory == locked { throw RemoteLocationUnreadableError.accessDenied(directory) }
            // 系统列目录不保证先后,按名字排好,中断才总停在同一处。
            return try await TVLocalDirectoryLister().list(directory).sorted { $0.name < $1.name }
        }
    }
}
#endif
