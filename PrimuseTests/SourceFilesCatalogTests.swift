import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// U12:音乐源的文件页在歌曲模型不在内存里时(真放掉、这次启动没装)从曲库目录答 —— 各目录(含子目录)的歌数、
/// 每一层列出来的文件是曲库里的哪几首(CUE 一个文件几首)、「播放这个文件夹」的队列,与模型在内存里时相同;页面不占用、
/// 不装模型、不读整库数组。目录读不了时页面要占用(`needsTheSongModel`),目录行不写数(不是 0);队列占用模型照原来取。
/// 目录上的改名、删除这类要整库数组的操作在模型不在内存里时占着模型做(装回来再做)。
@MainActor
final class SourceFilesCatalogTests: LibraryReadyCatalogFixture {
    private let folders = ["/", "/Music", "/Music/Ada", "/Music/Ada/Blue Room", "/Music/Live", "/Books", "/Nowhere", "/Share"]

    #if os(iOS)
    func testEmptyDriveOffersOneFullSizeActionAndOpensDirectorySelection() async throws {
        let source = MusicSource(id: UUID().uuidString, name: MusicSourceType.pan115.displayName, type: .pan115)
        let model = SourceFilesModel(sourceID: source.id)
        let (library, _) = try makeLaunchedTwin("empty-drive", songs: [])
        let connector = ScanTreeConnector(sourceID: source.id, tree: [:])
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        manager.catalogReaderProvider = { [weak library] in library?.readableCatalogReader }
        let store = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let services = AppServices.shared
        let actions = SourceDetailActions(
            scan: { _, _ in XCTFail("Choosing folders must not start a scan") },
            connectionSheet: { _, _, _ in AnyView(EmptyView()) },
            connectionSheetDidClose: {}, editSheet: { _ in AnyView(EmptyView()) }
        )
        let page = SourceFolderPage(source: source, location: .root(for: source), model: model, actions: actions)
            .sourceStorageUsage(model.storage, songCount: 0)
        let root = NavigationStack { page }
            .environment(manager).environment(store).environment(library)
            .environment(services.scanService).environment(services.scraperService)
            .environment(services.metadataBackfill).environment(services.playerService)
            .environment(services.themeService)
            .dynamicTypeSize(.accessibility1)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            previous?.makeKey()
        }
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 844)
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()

        func elements(_ identifier: String) -> [NSObject] {
            window.layoutIfNeeded()
            var seen = Set<ObjectIdentifier>()
            var matches: [NSObject] = []
            func visit(_ item: NSObject) {
                guard seen.insert(ObjectIdentifier(item)).inserted else { return }
                if item.responds(to: NSSelectorFromString("accessibilityIdentifier")),
                   item.value(forKey: "accessibilityIdentifier") as? String == identifier {
                    matches.append(item)
                }
                let count = item.accessibilityElementCount()
                if (1..<500).contains(count) {
                    for i in 0..<count {
                        if let child = item.accessibilityElement(at: i) as? NSObject { visit(child) }
                    }
                }
                if let view = item as? UIView {
                    for subview in view.subviews where !subview.isHidden { visit(subview) }
                }
            }
            visit(window)
            return matches
        }

        let chooseID = "source.files.chooseDirectories"
        let doneID = "source.files.finishEditing"
        let storageID = "source.files.storage"
        try await waitUntil("folder setup loaded") {
            model.storage.usage != nil && elements(chooseID).first?.accessibilityFrame.isEmpty == false
        }
        XCTAssertEqual(model.storage.usage?.totalBytes, 0)
        XCTAssertEqual(elements(storageID).count, 1)
        XCTAssertEqual(elements(chooseID).count, 1)
        let button = try XCTUnwrap(elements(chooseID).first)
        XCTAssertGreaterThanOrEqual(button.accessibilityFrame.height, 44)
        XCTAssertEqual(button.accessibilityFrame.midX, window.bounds.midX, accuracy: 1)
        XCTAssertTrue(button.accessibilityActivate())
        try await waitUntil("folder editor opened") {
            model.isEditingScope && !elements(doneID).isEmpty && elements(storageID).isEmpty
        }
        XCTAssertEqual(model.scopeEditingDraft, [])
        let done = try XCTUnwrap(elements(doneID).first)
        XCTAssertTrue(done.accessibilityActivate())
        try await waitUntil("folder setup restored") { !model.isEditingScope && !elements(chooseID).isEmpty }

        var configured = source
        configured.extraConfig = MusicSource.encodeScannedDirectories(["101"], into: nil, type: source.type)
        configured.scannedDirectoryDisplayNames = ["101": "Studio"]
        store.upsert(configured)
        try await waitUntil("existing folders can be managed") {
            !elements("source.files.manageDirectories").isEmpty && elements(chooseID).isEmpty
        }
    }

    /// 在下一层勾着目录，连同文件页一口气退掉（在侧栏换一项、再点一下选中的标签、长按返回键）：勾好的照样存下来，
    /// 和一层一层退回去一样。根页那时被盖着，它的 `onDisappear` 早在推进下一层时就来过了。
    func testFolderChoicesAreSavedWhenThePagesAreLeftAllAtOnce() async throws {
        // 停用着的源存了新的目录也不会开始扫，这里只看存没存。
        let source = MusicSource(
            id: UUID().uuidString, name: "Attic Shelf", type: .sftp, isEnabled: false,
            extraConfig: MusicSource.encodeScannedDirectories(["/Harbour"], into: nil, type: .sftp)
        )
        let files = SourceFilesModel(sourceID: source.id)
        let (library, _) = try makeLaunchedTwin("files-left-at-once", songs: [])
        let connector = ScanTreeConnector(sourceID: source.id, tree: [
            "/Harbour/Pier Nine/1.flac": (size: 1_000, revision: "a"), "/Orchard/1.flac": (size: 1_000, revision: "a"),
        ])
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        manager.catalogReaderProvider = { [weak library] in library?.readableCatalogReader }
        let store = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        store.upsert(source)
        let services = AppServices.shared
        let actions = SourceDetailActions(
            scan: { _, _ in XCTFail("Leaving must not scan a disabled source") },
            connectionSheet: { _, _, _ in AnyView(EmptyView()) },
            connectionSheetDidClose: {}, editSheet: { _ in AnyView(EmptyView()) }
        )
        let page = SourceFolderPage(source: source, location: .root(for: source), model: files, actions: actions)
            .sourceStorageUsage(files.storage, songCount: 0)
        // 列出来以后自己点进 Harbour，不靠辅助功能去点行。
        setenv("PRIMUSE_DEBUG_SOURCE_FOLDER", "Harbour", 1)
        defer { unsetenv("PRIMUSE_DEBUG_SOURCE_FOLDER") }
        files.beginScopeEditing(directories: source.scannedDirectories)
        let window = try host(
            SourceFilesOpener { page }
                .environment(manager).environment(store).environment(library)
                .environment(services.scanService).environment(services.scraperService)
                .environment(services.metadataBackfill).environment(services.playerService)
                .environment(services.themeService)
        )
        defer { unhost(window) }

        func navigationStack(in controller: UIViewController) -> UINavigationController? {
            if let navigation = controller as? UINavigationController { return navigation }
            return controller.children.lazy.compactMap { navigationStack(in: $0) }.first
        }
        let stack = try XCTUnwrap(window.rootViewController.flatMap { navigationStack(in: $0) })
        try await waitUntil("a folder is open on top of the files page") {
            stack.viewControllers.count == 3 && stack.transitionCoordinator == nil
        }
        files.updateScopeEditingDraft(["/Harbour", "/Orchard"])
        // 只是往下一层走不算离开：那一下的判断早过了，还在勾选。
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(files.isEditingScope)
        XCTAssertEqual(store.source(id: source.id)?.scannedDirectories, ["/Harbour"])

        stack.popToRootViewController(animated: false)
        try await waitUntil("the choices are saved") {
            store.source(id: source.id)?.scannedDirectories.sorted() == ["/Harbour", "/Orchard"]
        }
        XCTAssertFalse(files.isEditingScope)
    }
    #endif

    /// 两层列出来的文件:一层四首加一个不在曲库里的,一层是 CUE 两轨共用的文件。
    private func listings() -> [(location: String, listing: SourceFileBrowserPolicy.Listing)] {
        func listing(_ directory: String, _ names: [String]) -> SourceFileBrowserPolicy.Listing {
            SourceFileBrowserPolicy.listing(of: names.map {
                SourceFileBrowserPolicy.Entry(name: $0, path: "\(directory)/\($0)", isDirectory: false, size: 1, modifiedDate: nil)
            })
        }
        return [
            ("/Music/Ada/Blue Room", listing("/Music/Ada/Blue Room", ["1.flac", "2.flac", "3.flac", "4.flac", "5.flac"])),
            ("/Music/Live", listing("/Music/Live", ["set.flac"])),
        ]
    }

    private struct Picture: Equatable {
        var counts: [String: Int?] = [:]
        var files: [String: [String]] = [:]
        var queues: [String: [String]] = [:]
    }

    private func picture(_ model: SourceFilesModel, library: MusicLibrary, _ step: String) async throws -> Picture {
        var picture = Picture()
        for (location, listing) in listings() {
            _ = model.listed(listing, at: location, library: library)
        }
        try await waitUntil("\(step): rows answered") { model.isLoaded && (!model.readsTheCatalog || model.countsAnswered) }
        for folder in folders { picture.counts[folder] = model.folderCount(folder) }
        for (_, listing) in listings() {
            for file in listing.audioFiles { picture.files[file.entry.path] = model.songs(atPath: file.entry.path).map(\.id) }
        }
        for folder in ["/", "/Music", "/Music/Ada", "/Nowhere"] {
            picture.queues[folder] = await model.queue(underFolder: folder, library: library)?.map(\.id)
        }
        return picture
    }

    private func loadedPicture(_ library: MusicLibrary) async throws -> Picture {
        XCTAssertTrue(library.isReady)
        let model = SourceFilesModel(sourceID: Self.sourceA)
        model.refresh(library: library, countsFolders: true)
        let picture = try await picture(model, library: library, "loaded")
        XCTAssertTrue(model.readsTheCatalog)
        XCTAssertEqual(picture.counts["/Music/Ada/Blue Room"], 4)
        XCTAssertEqual(picture.files["/Music/Live/set.flac"]?.count, 2, "the CUE file is two songs")
        XCTAssertEqual(picture.files["/Music/Ada/Blue Room/5.flac"], [], "not in the library")
        XCTAssertGreaterThan(picture.queues["/Music"]?.count ?? 0, 5)
        return picture
    }

    #if os(iOS)
    /// 音乐源那一页：点一下卡片打开文件页。这里一出来就打开，退回来不再打开。
    private struct SourceFilesOpener<Page: View>: View {
        @ViewBuilder let page: Page
        @State private var isOpen = false
        @State private var opened = false

        var body: some View {
            NavigationStack {
                Color.clear
                    .navigationDestination(isPresented: $isOpen) { page }
                    .onAppear {
                        guard !opened else { return }
                        opened = true
                        isOpen = true
                    }
            }
        }
    }
    #endif

    private func assertFromTheCatalog(
        _ library: MusicLibrary, _ expected: Picture, _ step: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let model = SourceFilesModel(sourceID: Self.sourceA)
        model.refresh(library: library, countsFolders: true)
        XCTAssertTrue(model.readsTheCatalog, "\(step): from the catalog", file: file, line: line)
        XCTAssertNil(model.folderCount("/Music"), "\(step): no number before the counts arrive", file: file, line: line)
        XCTAssertFalse(model.needsTheSongModel(library), "\(step): the page does not hold", file: file, line: line)
        let actual = try await picture(model, library: library, step)
        XCTAssertEqual(actual.counts, expected.counts, "\(step): folder counts", file: file, line: line)
        XCTAssertEqual(actual.files, expected.files, "\(step): the songs of each listed file", file: file, line: line)
        XCTAssertEqual(actual.queues, expected.queues, "\(step): folder queues", file: file, line: line)
        XCTAssertFalse(model.needsTheSongModel(library), file: file, line: line)
    }

    func testSourceFilePageFromTheCatalogEqualsTheModel() async throws {
        let prefix = "source-files"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let expected = try await loadedPicture(library)

        let before = try await releaseForReal(library)
        try await assertFromTheCatalog(library, expected, "released")
        assertNoLoadAndNoArrayRead(library, since: before, "released")

        // 目录读不了:目录行不写数(不是 0),队列也返回 nil 而不是空数组,不把模型装回来。
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        let stuck = SourceFilesModel(sourceID: Self.sourceA)
        stuck.refresh(library: library, countsFolders: true)
        XCTAssertFalse(stuck.needsTheSongModel(library), "never holds the song model")
        XCTAssertNil(stuck.folderCount("/Music"), "not a zero")
        assertNoLoadAndNoArrayRead(library, since: before, "released, catalog unreadable, page")
    }

    func testFolderActionsRunWithoutHoldingTheSongModelWhileReleased() async throws {
        let prefix = "source-folder-actions"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        func underMusic() throws -> [String] {
            let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
            let rows = try catalog.readingOneVersion {
                try $0.relocatableSongs(sourceID: Self.sourceA, from: "/Music", to: "/Moved")
            }.value
            return try XCTUnwrap(rows).map(\.id)
        }
        let loaded = try await SourceFolderActionHold.run(library) { try underMusic() }
        XCTAssertGreaterThan(loaded.count, 5)
        let before = try await releaseForReal(library)
        let ran = try await SourceFolderActionHold.run(library) { try underMusic() }
        XCTAssertEqual(ran, loaded, "the operation read from the catalog")
        assertNoLoadAndNoArrayRead(library, since: before, "folder action from catalog")
    }

    /// 文件页上看着没入库的文件:曲库里确实没有才删;读不了时报错、文件不动;其实有歌时把歌交回去,不只删掉文件。
    func testDeletingAFileAsksTheLibraryBeforeTreatingItAsUnlisted() async throws {
        let prefix = "source-file-delete"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let music = directory.appendingPathComponent("disk", isDirectory: true)
        let live = music.appendingPathComponent("Music/Live", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        for name in ["set.flac", "loose.flac"] { try Data("audio".utf8).write(to: live.appendingPathComponent(name)) }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: live.appendingPathComponent(name).path) }
        let source = MusicSource(id: Self.sourceA, name: "Disk", type: .local, basePath: music.path)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in
            LocalFileSource(sourceID: source.id, basePath: music)
        })
        let operations = SourceFolderOperations(
            sourceManager: manager, scanService: AppServices.shared.scanService, library: library,
            sourcesStore: SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources")),
            player: AudioPlayerService(sourceManager: manager, library: library, activateAudioSession: { _ in })
        )

        let mirror = try XCTUnwrap(library.catalogHost?.mirror)
        mirror.setReadable(false)
        for name in ["set.flac", "loose.flac"] {
            do {
                _ = try await operations.deleteUnlisted(file: "/Music/Live/\(name)", in: source)
                XCTFail("\(name): refused while the library cannot be read")
            } catch SourceFolderActionHoldError.libraryNotReady {}
            XCTAssertTrue(exists(name))
        }

        mirror.setReadable(true)
        try await waitUntil("library readable") { library.lookupOutsideTheModel != nil }
        let tracks = try await operations.deleteUnlisted(file: "/Music/Live/set.flac", in: source)
        XCTAssertEqual(tracks.count, 2, "both CUE tracks come back for the caller to delete")
        XCTAssertTrue(exists("set.flac"), "a file with songs is not deleted here")
        let none = try await operations.deleteUnlisted(file: "/Music/Live/loose.flac", in: source)
        XCTAssertEqual(none.map(\.id), [])
        XCTAssertFalse(exists("loose.flac"))
    }

    func testSourceFilePageAfterALaunchThatDidNotLoadTheSongModel() async throws {
        let unloaded = try await launchWithoutTheSongModel("source-files-unloaded")
        let expected = try await loadedPicture(unloaded.source)
        let stats = TwinBaseline()
        try await assertFromTheCatalog(unloaded.library, expected, "unloaded launch")
        assertNoLoadAndNoArrayRead(unloaded.library, since: stats, "unloaded launch")
    }

    func testFileSelectionDoesNotBorrowTheOtherSpellingsSong() async throws {
        let names = ["Caf\u{e9}.flac", "Cafe\u{301}.flac"]
        let paths = names.map { "/Music/" + $0 }
        let song = Song(id: "indexed", title: "Track", fileFormat: .flac, filePath: paths[0], sourceID: Self.sourceA)
        let (library, _) = try makeLaunchedTwin("distinct-spellings", songs: [song])
        _ = try await releaseForReal(library)
        let model = SourceFilesModel(sourceID: Self.sourceA)
        model.refresh(library: library, countsFolders: true)
        let entries = names.indices.map {
            SourceFileBrowserPolicy.Entry(name: names[$0], path: paths[$0], isDirectory: false, size: 1, modifiedDate: nil)
        }
        let listing = model.listed(SourceFileBrowserPolicy.listing(of: entries), at: "/Music", library: library)
        try await waitUntil("catalog and two separate file rows loaded") { model.isLoaded && model.countsAnswered }
        let folder = SourceFolderLocation(path: "/Music", title: "Music", ancestors: [])
        let selections = listing.audioFiles.map { SourceFileSelection(file: $0, folder: folder) }
        XCTAssertEqual(Set(selections.map(\.id)).count, 2)
        XCTAssertEqual(model.songs(atPath: paths[0]).map(\.id), [song.id])
        XCTAssertTrue(model.songs(atPath: paths[1]).isEmpty)
    }

    func testSourceFilesModelRefreshesWhenCatalogUpdatesAfterModelLoads() async throws {
        let prefix = "source-files-subscan"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        _ = try await releaseForReal(library)

        let model = SourceFilesModel(sourceID: Self.sourceA)
        model.refresh(library: library, countsFolders: true)
        let pendingPath = "/Music/Ada/Blue Room/5.flac"
        _ = model.listed(
            SourceFileBrowserPolicy.listing(of: [
                SourceFileBrowserPolicy.Entry(name: "5.flac", path: pendingPath, isDirectory: false, size: 1, modifiedDate: nil)
            ]),
            at: "/Music/Ada/Blue Room",
            library: library
        )
        try await waitUntil("initial catalog listing loaded") { model.isLoaded && model.countsAnswered }
        XCTAssertEqual(model.songs(atPath: pendingPath), [])
        XCTAssertEqual(model.folderCount("/Music/Ada/Blue Room"), 4)

        // Simulate a folder scan adding songs to the catalog while the user
        // stays inside a subfolder (where the root page's onChange does not fire).
        let added = Song(
            id: "\(prefix)-added-5", title: "Track 5", albumTitle: "Blue Room",
            artistName: "Ada", duration: 180, fileFormat: .flac,
            filePath: pendingPath, sourceID: Self.sourceA, fileSize: 1024
        )
        library.addSongs([added], affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false)
        await assertShadowMatches(library, "after-merge")

        try await waitUntil("model refreshes catalog listing and reflects added song") {
            model.readsTheCatalog
                && model.songs(atPath: pendingPath).map(\.id) == [added.id]
                && model.folderCount("/Music/Ada/Blue Room") == 5
        }
    }
}
