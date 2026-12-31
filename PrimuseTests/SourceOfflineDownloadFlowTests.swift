import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse
#if os(iOS)
import UIKit
#endif

/// #652:音乐源的「全部下载」从点下去到收尾。来源页、详情页和 Mac 来源页共用一份状态:先估算再确认,估算中能取消,
/// 离线模式先说明再恢复联网,自己停下的不当成失败,「浏览文件夹」里在根目录上开始的那一轮算同一件事。
@MainActor
final class SourceOfflineDownloadFlowTests: LibraryReadyCatalogFixture {
    private var retries = 0
    private var retryDelay: Duration = .zero

    override func setUp() async throws {
        try await super.setUp()
        retries = OfflineSourceCachePageFeed.pageRetries
        retryDelay = OfflineSourceCachePageFeed.pageRetryDelay
        OfflineSourceCachePageFeed.pageRetries = 0
        OfflineSourceCachePageFeed.pageRetryDelay = .milliseconds(10)
    }

    override func tearDown() async throws {
        OfflineSourceCachePageFeed.pageRetries = retries
        OfflineSourceCachePageFeed.pageRetryDelay = retryDelay
        try await super.tearDown()
    }

    @MainActor
    private struct Setup {
        let source: MusicSource
        let songs: [Song]
        let library: MusicLibrary
        let manager: SourceManager
        let services: SourceOfflineDownloadFlow.Services
        let flow = SourceOfflineDownloadFlow()

        func entry(_ placement: SourceOfflineDownloadFlow.Placement = .button) -> SourceOfflineDownloadEntry {
            flow.entry(for: source, placement: placement, library: library, sourceManager: manager)
        }

        func tap() {
            flow.tap(entry(), source: source, services: services)
        }
    }

    /// 每个用例用自己的源 id。缓存目录属于哪份连接设置按源 id 记着(进程里记清理的代次,也存盘):别的用例拿同一个 id
    /// 配过别的服务器的话,这里的目录一直核对不完,每一首都在碰到连接之前失败、各重试几轮,一轮要拖上一分钟。
    private static func sourceID(_ name: String) -> String { "\(name)-source" }

    private func setup(
        _ name: String, type: MusicSourceType = .webdav,
        connector makeConnector: (String) -> any MusicSourceConnector = { HangingConnector(sourceID: $0) }
    ) async throws -> Setup {
        let sourceID = Self.sourceID(name)
        let fixture = Self.catalogFixture(prefix: name).map { song -> Song in
            guard song.sourceID == Self.sourceA else { return song }
            var own = song
            own.sourceID = sourceID
            return own
        }
        let (library, _) = try makeLaunchedTwin(name, songs: [], extra: fixture)
        await assertShadowMatches(library, "fixture")
        let songs = SourceManager.offlineBatchCandidates(library.playableSongs(forSourceID: sourceID))
        let source = MusicSource(
            id: sourceID, name: "Attic NAS", type: type, host: "attic.invalid", useSsl: true, authType: .none,
            songCount: songs.count
        )
        let connector = makeConnector(sourceID)
        let manager = SourceManager(
            sourcesProvider: { [source] }, songsProvider: { songs }, connectorFactory: { _ in connector }
        )
        manager.catalogReaderProvider = { [weak library] in library?.readableCatalogReader }
        manager.syncOfflineModeSources([source])
        let store = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("\(name)-sources"))
        store.upsert(source)
        _ = SourceCachePlayableSources.shared.hasPlayableSongs(source.id, library: library)
        await SourceCachePlayableSources.shared.waitForAnswer()
        // 先把离线目录校验推到完成,否则每首都在碰到连接之前就结束。
        await manager.ensureOfflineAudioSnapshot(for: try XCTUnwrap(songs.first))
        XCTAssertTrue(manager.audioCacheReadsAreAllowed(for: sourceID), "the cache folder is known to belong to this connection")
        return Setup(
            source: source, songs: songs, library: library, manager: manager,
            services: SourceOfflineDownloadFlow.Services(library: library, sourceManager: manager, sourcesStore: store)
        )
    }

    private func confirmation(_ flow: SourceOfflineDownloadFlow) async throws -> SourceOfflineDownloadRequest {
        try await waitUntil("the estimate is ready") { flow.prompt != nil }
        guard case .confirm(let request)? = flow.prompt else {
            XCTFail("the estimate ends in a confirmation")
            throw CancellationError()
        }
        flow.promptDidClose(id: SourceOfflineDownloadPrompt.confirm(request).id)
        return request
    }

    func testTheDownloadIsConfirmedWithItsSongCountAndSize() async throws {
        let setup = try await setup("flow-confirm")
        let expected = await setup.manager.offlineSourceCacheEstimate(for: setup.songs)
        XCTAssertEqual(setup.entry(), .available)
        setup.tap()
        XCTAssertEqual(setup.entry(), .preparing, "the tap answers at once")
        XCTAssertNil(setup.flow.prompt)

        let request = try await confirmation(setup.flow)
        XCTAssertEqual(request.source.id, setup.source.id)
        XCTAssertEqual(request.estimate, expected)
        XCTAssertEqual(request.estimate.totalCount, setup.songs.count)
        XCTAssertEqual(setup.entry(), .available)
        XCTAssertTrue(setup.manager.activeOfflineSourceCacheSourceIDs.isEmpty, "nothing downloads before the confirmation")
        let message = SourceOfflineDownloadText.confirmationMessage(for: request)
        XCTAssertTrue(message.contains(setup.source.name), message)
        XCTAssertTrue(message.contains("\(setup.songs.count)"), message)
    }

    func testTappingAgainWhilePreparingCancels() async throws {
        let setup = try await setup("flow-cancel")
        setup.tap()
        XCTAssertEqual(setup.entry(), .preparing)
        setup.tap()
        XCTAssertEqual(setup.entry(), .available)
        XCTAssertNil(setup.flow.preparingSourceID)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(setup.flow.prompt, "a cancelled estimate does not ask anything")
        XCTAssertNil(setup.flow.run)
    }

    func testAnUnreadableCatalogAsksNothingAndStartsNothing() async throws {
        let setup = try await setup("flow-unreadable")
        let revisions = try XCTUnwrap(setup.library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        setup.flow.request(setup.source, services: setup.services)
        try await waitUntil("the estimate gave up") { setup.flow.preparingSourceID == nil }
        XCTAssertNil(setup.flow.prompt)
        XCTAssertNil(setup.flow.run)
        XCTAssertTrue(setup.manager.activeOfflineSourceCacheSourceIDs.isEmpty)
    }

    /// 测试里明文连接的提示一律按「不同意」答。
    func testDecliningPlainHTTPAsksNothingFurther() async throws {
        let setup = try await setup("flow-http")
        let source = MusicSource(id: setup.source.id, name: "Attic Server", type: .navidrome, host: "music.example.com", useSsl: false)
        XCTAssertNotNil(source.untrustedPlainHTTPTarget)
        XCTAssertNil(setup.source.untrustedPlainHTTPTarget, "HTTPS needs no extra consent")
        setup.services.sourcesStore.upsert(source)
        let share = MusicSource(id: "cellar", name: "Cellar NAS", type: .smb, host: "music.example.com")
        XCTAssertNil(share.untrustedPlainHTTPTarget, "a file share does not use HTTP")
        setup.flow.request(source, services: setup.services)
        XCTAssertEqual(setup.flow.preparingSourceID, source.id)
        try await waitUntil("declined") { setup.flow.preparingSourceID == nil }
        XCTAssertNil(setup.flow.prompt)
    }

    /// 传入旧拷贝的明文 HTTP 源时，仓库里已升级到 HTTPS 不应再拿旧明文地址弹窗，且确认请求携带实时源；
    /// 源被停用或删除时直接中止估算、不弹确认框。
    func testRequestUsesLiveStoreSourceOverStalePlainHTTPAndAbortsWhenRemovedOrDisabled() async throws {
        let setup = try await setup("flow-http-live")
        let stalePlainHTTP = MusicSource(
            id: setup.source.id,
            name: "Stale HTTP Copy",
            type: .navidrome,
            host: "stale-http.example.com",
            useSsl: false
        )
        XCTAssertNotNil(stalePlainHTTP.untrustedPlainHTTPTarget)
        // 仓库里的实时源仍是 HTTPS（setup.source.useSsl == true）：不应回退拿 stalePlainHTTP 弹明文询问。
        setup.flow.request(stalePlainHTTP, services: setup.services)
        try await waitUntil("confirmed with live HTTPS source") { setup.flow.preparingSourceID == nil }
        guard case .confirm(let request)? = setup.flow.prompt else {
            XCTFail("expected confirm prompt using live HTTPS source, got \(String(describing: setup.flow.prompt))")
            return
        }
        XCTAssertEqual(request.source.host, setup.source.host)
        XCTAssertTrue(request.source.useSsl)
        setup.flow.promptDidClose(id: SourceOfflineDownloadPrompt.confirm(request).id)

        // 源停用后不应弹窗。
        setup.services.sourcesStore.setEnabledOnThisDevice(setup.source.id, false)
        setup.flow.request(setup.source, services: setup.services)
        try await waitUntil("aborted disabled source") { setup.flow.preparingSourceID == nil }
        XCTAssertNil(setup.flow.prompt)

        // 源重新启用后删除，同样不应弹窗。
        setup.services.sourcesStore.setEnabledOnThisDevice(setup.source.id, true)
        setup.services.sourcesStore.remove(id: setup.source.id)
        setup.flow.request(setup.source, services: setup.services)
        try await waitUntil("aborted deleted source") { setup.flow.preparingSourceID == nil }
        XCTAssertNil(setup.flow.prompt)
    }

    /// 全局和这个源自己的离线开关都开着:恢复联网要两个都关,只关一个的话每首歌都会失败。
    func testOfflineModeExplainsItselfAndGoesFullyOnline() async throws {
        let setup = try await setup("flow-offline")
        setup.manager.setSourceManuallyOffline(true, sourceID: setup.source.id)
        setup.manager.setGlobalOfflineMode(true)
        defer {
            setup.manager.setGlobalOfflineMode(false)
            setup.manager.setSourceManuallyOffline(false, sourceID: setup.source.id)
        }
        XCTAssertEqual(setup.entry(), .offlineMode)
        setup.tap()
        guard case .offlineMode(let source)? = setup.flow.prompt else {
            XCTFail("the tap explains why the download cannot start")
            return
        }
        XCTAssertNil(setup.flow.preparingSourceID)

        setup.flow.leaveOfflineMode(for: source, services: setup.services)
        setup.flow.promptDidClose(id: SourceOfflineDownloadPrompt.offlineMode(source).id)
        XCTAssertFalse(setup.manager.isGlobalOfflineMode)
        XCTAssertFalse(setup.manager.isSourceManuallyOffline(source))
        XCTAssertEqual(setup.flow.preparingSourceID, source.id, "the download goes on")
        _ = try await confirmation(setup.flow)
    }

    func testStoppingARunIsNotReportedAsAFailure() async throws {
        let setup = try await setup("flow-stop")
        defer { setup.manager.deleteSourceCaches(sourceID: setup.source.id) }
        setup.tap()
        let request = try await confirmation(setup.flow)
        setup.flow.start(request, sourceManager: setup.manager)
        XCTAssertTrue(setup.entry().isDownloading, "the card changes before the run is registered")
        XCTAssertEqual(setup.flow.startingProgress(sourceID: setup.source.id)?.totalCount, setup.songs.count)
        try await waitUntil("the run is registered") { setup.entry() == .downloading(canStop: true) }

        let run = try XCTUnwrap(setup.flow.run)
        setup.flow.start(request, sourceManager: setup.manager)
        XCTAssertEqual(setup.flow.run?.id, run.id, "a second confirmation does not replace the running download")

        setup.tap()
        guard case .stop(let sourceID, let name)? = setup.flow.prompt else {
            XCTFail("stopping asks first")
            return
        }
        XCTAssertEqual(sourceID, setup.source.id)
        XCTAssertEqual(name, setup.source.name)
        setup.flow.promptDidClose(id: SourceOfflineDownloadPrompt.stop(sourceID: sourceID, sourceName: name).id)
        setup.manager.stopWholeSourceDownload(sourceID: sourceID)
        try await waitUntil("the run ended") { setup.flow.run == nil }
        XCTAssertFalse(setup.manager.isDownloadingWholeSource(sourceID))
        XCTAssertNil(setup.flow.prompt, "a run the user stopped has no result to report")
        XCTAssertEqual(setup.entry(), .available)
    }

    /// 源要求重新登录:几首之后停下,结果说明原因。
    func testAFinishedRunReportsItsResult() async throws {
        let setup = try await setup("flow-result", connector: { SignInRequiredConnector(sourceID: $0) })
        defer { setup.manager.deleteSourceCaches(sourceID: setup.source.id) }
        setup.tap()
        let request = try await confirmation(setup.flow)
        setup.flow.start(request, sourceManager: setup.manager)
        try await waitUntil("the run ended", timeout: .seconds(30)) { setup.flow.prompt != nil }
        guard case .completed(let completion)? = setup.flow.prompt else {
            XCTFail("a run that ended by itself reports its result")
            return
        }
        XCTAssertNil(setup.flow.run)
        XCTAssertEqual(completion.sourceName, setup.source.name)
        XCTAssertEqual(completion.result.completedCount, 0)
        XCTAssertFalse(completion.result.succeeded)
        XCTAssertEqual(completion.result.stopReason, .sourceAuthentication)
        XCTAssertEqual(
            SourceOfflineDownloadText.completionTitle(for: completion.result), String(localized: "source_cache_stopped_title")
        )
        XCTAssertNotEqual(
            SourceOfflineDownloadText.completionTitle(for: completion.result), String(localized: "source_cache_success_title")
        )
    }

    /// 别处直接下同一个源会顶掉正在下的这一轮:源还在下,不能报「部分失败」。
    func testAReplacedRunReportsNothing() async throws {
        let setup = try await setup("flow-replaced")
        defer { setup.manager.deleteSourceCaches(sourceID: setup.source.id) }
        setup.tap()
        let request = try await confirmation(setup.flow)
        setup.flow.start(request, sourceManager: setup.manager)
        try await waitUntil("the run is registered") { setup.entry() == .downloading(canStop: true) }

        let manager = setup.manager
        let sourceID = setup.source.id
        let songs = setup.songs
        let replacement = Task { @MainActor in
            await manager.downloadSourceForOffline(sourceID: sourceID, sourceName: "Attic NAS", songs: songs)
        }
        try await waitUntil("the first run gave way") { setup.flow.run == nil }
        XCTAssertNil(setup.flow.prompt, "the source is still downloading, nothing failed")
        XCTAssertEqual(setup.entry(), .downloading(canStop: true))

        manager.stopWholeSourceDownload(sourceID: sourceID)
        _ = await replacement.value
        XCTAssertFalse(manager.isDownloadingWholeSource(sourceID))
        XCTAssertNil(setup.flow.prompt)
    }

    /// 量一个源的占用要把它的歌从目录走一遍:开始下载时不量,下完只量它自己。
    func testAFinishedDownloadMeasuresOnlyItsOwnSource() async {
        let meter = StorageMeter(answers: ["attic": 10, "cellar": 20, "porch": 30])
        let sizes = SourceCardStorageSizes()
        await sizes.measureAll(["attic", "cellar", "porch"]) { await meter.measure($0) }
        XCTAssertEqual(sizes.bytes, ["attic": 10, "cellar": 20, "porch": 30])

        meter.answers = ["attic": 15, "cellar": 25, "porch": 35]
        meter.measured = []
        await sizes.downloadsChanged(from: [], to: ["attic", "cellar"]) { await meter.measure($0) }
        XCTAssertEqual(meter.measured, [], "starting a download measures nothing")
        await sizes.downloadsChanged(from: ["attic", "cellar"], to: ["cellar"]) { await meter.measure($0) }
        XCTAssertEqual(meter.measured, ["attic"])
        XCTAssertEqual(sizes.bytes, ["attic": 15, "cellar": 20, "porch": 30])

        // 目录答不出:留着上一份,不当成 0。
        meter.answers = ["cellar": 25]
        await sizes.downloadsChanged(from: ["attic"], to: []) { await meter.measure($0) }
        await sizes.measureAll(["cellar", "attic"]) { await meter.measure($0) }
        XCTAssertEqual(sizes.bytes, ["attic": 15, "cellar": 20, "porch": 30])
        await sizes.measureAll(["cellar"]) { await meter.measure($0) }
        XCTAssertEqual(sizes.bytes, ["cellar": 25], "a removed source leaves no size behind")
    }

    /// 被别的源占着时点一下,问的是要不要停下那一个。
    func testABlockedTapOffersToStopTheOtherSource() async throws {
        let setup = try await setup("flow-blocked")
        let other = MusicSource(id: "cellar", name: "Cellar NAS", type: .smb, host: "cellar.invalid", songCount: 3)
        setup.flow.tap(.blockedByAnotherSource(sourceID: setup.source.id), source: other, services: setup.services)
        guard case .stop(let sourceID, let name)? = setup.flow.prompt else {
            XCTFail("the tap explains what is in the way")
            return
        }
        XCTAssertEqual(sourceID, setup.source.id)
        XCTAssertEqual(name, "Attic NAS")
    }

    func testDownloadingTheRootFolderCountsAsTheSameDownload() async throws {
        let setup = try await setup("flow-root")
        defer { setup.manager.deleteSourceCaches(sourceID: setup.source.id) }
        let index = LibraryFolderIndexBuilder.build(
            sources: [LibraryFolderSourceDescriptor(source: setup.source)], songs: setup.library.visibleSongs,
            spokenWordSongIDs: setup.library.spokenWordSongIDs
        )
        let root = try XCTUnwrap(index.sourceNode(for: setup.source.id))
        let ownerID = SourceManager.rootFolderBatchOwnerID(sourceID: setup.source.id)
        XCTAssertEqual(FolderOfflineDownloadRequest.ownerID(for: root.id), ownerID)

        setup.manager.downloadForOffline(songs: setup.songs, ownerID: ownerID)
        XCTAssertEqual(setup.entry(), .downloading(canStop: true))
        XCTAssertTrue(setup.manager.isDownloadingWholeSource(setup.source.id))
        setup.manager.stopWholeSourceDownload(sourceID: setup.source.id)
        try await waitUntil("stopped") { !setup.manager.isDownloadingWholeSource(setup.source.id) }
        XCTAssertEqual(setup.entry(), .available)
    }

    /// 本机文件夹里的 `.strm` 指向网上的音频:看得见的按钮不摆,长按菜单里照旧能整源下载。
    func testALocalSourceKeepsItsMenuItem() async throws {
        let setup = try await setup("flow-local", type: .local)
        XCTAssertEqual(setup.entry(.button), .hidden)
        XCTAssertEqual(setup.entry(.contextMenu), .available)
    }

    /// 目录还没答出时,没有歌的源不先摆出按钮;有歌的源不等它。
    func testTheButtonDoesNotFlashOnAnEmptySource() async throws {
        let setup = try await setup("flow-flash")
        var empty = setup.source
        empty.songCount = 0
        let sources = SourceCachePlayableSources()
        XCTAssertTrue(sources.hasPlayableSongsToOffer(setup.source, library: setup.library))
        XCTAssertFalse(sources.hasPlayableSongsToOffer(empty, library: setup.library))
        await sources.waitForAnswer()
        XCTAssertTrue(sources.hasPlayableSongsToOffer(empty, library: setup.library), "the catalog's answer wins")
        let hidden = MusicSource(id: "no-such-source", name: "Empty", type: .smb, songCount: 9)
        XCTAssertFalse(sources.hasPlayableSongsToOffer(hidden, library: setup.library), "the catalog's answer wins")
    }

    func testLeavingTheSourcesPageDropsTheEstimate() async throws {
        let setup = try await setup("flow-leave")
        setup.tap()
        setup.flow.ownerDidLeave()
        XCTAssertNil(setup.flow.preparingSourceID)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(setup.flow.prompt)
    }

    #if os(iOS)
    // MARK: - 界面

    private func withWindow(height: CGFloat = 667, _ body: @MainActor (UIWindow) async throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            previous?.makeKey()
        }
        window.frame = CGRect(x: 0, y: 0, width: 375, height: height)
        try await body(window)
    }

    private func element(_ identifier: String, in window: UIWindow) -> NSObject? {
        window.layoutIfNeeded()
        return AccessibilityTreeForTests.first(in: window) { item in
            item.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                && item.value(forKey: "accessibilityIdentifier") as? String == identifier
        }
    }

    /// 带着这句话的元素在屏幕上的位置;外层容器也可能带着同一句,取最小的那个。
    private func frame(labelled key: String.LocalizationValue, in window: UIWindow) -> CGRect? {
        let label = String(localized: key)
        var frames: [CGRect] = []
        window.layoutIfNeeded()
        _ = AccessibilityTreeForTests.first(in: window) { item in
            if item.accessibilityLabel?.contains(label) == true, !item.accessibilityFrame.isEmpty {
                frames.append(item.accessibilityFrame)
            }
            return false
        }
        return frames.min { $0.width * $0.height < $1.width * $1.height }
    }

    /// 详情页那一行:来源页给了下载状态才有;点一下就开始估算。
    func testTheSourcePageRowStartsTheDownload() async throws {
        let setup = try await setup("flow-row")
        try await withWindow { window in
            let list = List { SourceConnectionRows(source: setup.source) }
                .environment(setup.library).environment(setup.manager).environment(setup.services.sourcesStore)
            let row = { () -> NSObject? in self.element("source.detail.download", in: window) }

            window.rootViewController = UIHostingController(rootView: list)
            window.makeKeyAndVisible()
            // 同一段里紧挨着的离线开关已经画出来了,才说得上「没有这一行」。
            try await waitUntil("the rows are shown") { frame(labelled: "offline_mode_title", in: window) != nil }
            XCTAssertNil(row(), "no row without the page that owns the download")

            window.rootViewController = UIHostingController(rootView: list.environment(setup.flow))
            try await waitUntil("the row is shown") { row() != nil }
            XCTAssertTrue(try XCTUnwrap(row()).accessibilityActivate())
            XCTAssertEqual(setup.flow.preparingSourceID, setup.source.id)
            _ = try await confirmation(setup.flow)
        }
    }

    /// 打开来源页再点进详情页。
    private func openSourcePage(_ setup: Setup, in window: UIWindow) async throws -> PromptPagesModel {
        let pages = PromptPagesModel()
        window.rootViewController = UIHostingController(
            rootView: PromptPages(model: pages, flow: setup.flow)
                .environment(setup.library).environment(setup.manager).environment(setup.services.sourcesStore)
        )
        window.makeKeyAndVisible()
        try await waitUntil("the list is shown") { pages.visible == ["list"] }
        pages.showsDetail = true
        try await waitUntil("the source page is shown") { pages.visible == ["detail"] }
        return pages
    }

    /// 提示弹出来了:轮到它,系统也真的画了警告框。
    private func waitUntilShown(
        _ prompt: SourceOfflineDownloadPrompt, in window: UIWindow, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil("the prompt is shown", file: file, line: line) {
            guard case .sourceOperation(let id)? = AppAlertCoordinator.shared.activeRequest, id.hasPrefix(prompt.id) else {
                return false
            }
            return window.rootViewController?.presentedViewController is UIAlertController
        }
    }

    /// 提示留着,但没占着弹窗位:证书、明文连接的提示排进来就轮得到。
    private func assertOtherAlertsGetTheirTurn(file: StaticString = #filePath, line: UInt = #line) async throws {
        let coordinator = AppAlertCoordinator.shared
        let other = AppAlertCoordinator.Request.transport(UUID())
        coordinator.enqueue(other)
        try await waitUntil("another alert gets its turn", file: file, line: line) { coordinator.activeRequest == other }
        coordinator.cancel(other)
    }

    private func close(_ flow: SourceOfflineDownloadFlow, in window: UIWindow) async throws {
        flow.ownerDidLeave()
        try await waitUntil("the request is withdrawn") { AppAlertCoordinator.shared.activeRequest == nil }
        try await waitUntil("the alert is gone") { window.rootViewController?.presentedViewController == nil }
    }

    /// 详情页上开着「编辑」这类弹出页时来了提示:先留着,弹出页收起来再弹。
    func testAPromptWaitsForTheSheetOverThePage() async throws {
        let setup = try await setup("flow-sheet")
        try await withWindow { window in
            let pages = try await openSourcePage(setup, in: window)
            pages.showsEditor = true
            try await waitUntil("the sheet is open") {
                pages.visible.contains("editor") && window.rootViewController?.presentedViewController != nil
            }
            setup.flow.tap(.blockedByAnotherSource(sourceID: setup.source.id), source: setup.source, services: setup.services)
            let prompt = try XCTUnwrap(setup.flow.prompt)
            try await waitUntil("the page heard about the prompt") { pages.promptID == prompt.id }
            try await assertOtherAlertsGetTheirTurn()
            XCTAssertEqual(setup.flow.prompt?.id, prompt.id, "the prompt is kept")

            pages.showsEditor = false
            try await waitUntilShown(prompt, in: window)
            try await close(setup.flow, in: window)
        }
    }

    /// 估算途中往里点开子文件夹:估算照常跑完,回到详情页再问。
    func testOpeningASubfolderKeepsTheEstimate() async throws {
        let setup = try await setup("flow-subfolder")
        try await withWindow { window in
            let pages = try await openSourcePage(setup, in: window)
            setup.tap()
            pages.showsFolder = true
            XCTAssertEqual(setup.flow.preparingSourceID, setup.source.id)
            try await waitUntil("the folder covers the page") { pages.visible == ["folder"] }
            try await waitUntil("the estimate is ready") { setup.flow.prompt != nil }
            let prompt = try XCTUnwrap(setup.flow.prompt)
            guard case .confirm = prompt else {
                XCTFail("the estimate ends in a confirmation")
                return
            }
            try await assertOtherAlertsGetTheirTurn()
            XCTAssertEqual(setup.flow.prompt?.id, prompt.id, "the prompt is kept")

            pages.showsFolder = false
            try await waitUntilShown(prompt, in: window)
            try await waitUntil("back on the source page") { pages.visible == ["detail"] }
            try await close(setup.flow, in: window)
        }
    }

    /// 在详情页上开始的下载,退回列表以后才停下:结果在列表上弹。
    func testADownloadFromTheSourcePageReportsOnTheList() async throws {
        let connector = SignInRequiredConnector(sourceID: Self.sourceID("flow-back"), waitsForRelease: true)
        let setup = try await setup("flow-back", connector: { _ in connector })
        defer { setup.manager.deleteSourceCaches(sourceID: setup.source.id) }
        try await withWindow { window in
            let pages = try await openSourcePage(setup, in: window)
            setup.tap()
            let request = try await confirmation(setup.flow)
            setup.flow.start(request, sourceManager: setup.manager)
            try await waitUntil("the run is registered") { setup.entry() == .downloading(canStop: true) }
            // 确认框还在收的时候退不回去。
            try await waitUntil("the confirmation is gone") { window.rootViewController?.presentedViewController == nil }

            pages.showsDetail = false
            try await waitUntil("back on the list") { pages.visible == ["list"] }
            XCTAssertNotNil(setup.flow.run, "leaving the source page does not stop the download")
            await connector.release()
            try await waitUntil("the run ended", timeout: .seconds(30)) { setup.flow.prompt != nil }
            let prompt = try XCTUnwrap(setup.flow.prompt)
            guard case .completed = prompt else {
                XCTFail("a run that ended by itself reports its result")
                return
            }
            try await waitUntilShown(prompt, in: window)
            try await close(setup.flow, in: window)
        }
    }

    func testCardOnlyShowsDownloadControlsWhileActive() async throws {
        let setup = try await setup("flow-capsule")
        // 选过目录的源才有「自动刷新」和「扫描」。
        var source = setup.source
        source.extraConfig = MusicSource.encodeScannedDirectories(["/Music"], into: nil, type: source.type)
        setup.services.sourcesStore.upsert(source)
        let downloadID = "sources.card.download.\(source.id)"
        let progressID = "sources.download.progress.\(source.id)"
        let ownerID = SourceManager.rootFolderBatchOwnerID(sourceID: source.id)
        let services = AppServices.shared
        for size in [DynamicTypeSize.large, .accessibility1] {
            // 窗口留得够高,卡片不用滚动就画得出来。
            try await withWindow(height: 2_400) { window in
                let page = NavigationStack { SourcesContentView() }
                    .environment(\.dynamicTypeSize, size)
                    .environment(setup.library).environment(setup.manager).environment(setup.services.sourcesStore)
                    .environment(services.scanService).environment(services.metadataBackfill)
                    .environment(services.appleMusic).environment(services.appleMusicLibrary)
                    .environment(services.scraperService).environment(services.scraperSettingsStore)
                    .environment(services.playerService).environment(services.playbackSettingsStore)
                    .environment(services.themeService).environment(services.musicIntelligence)
                window.rootViewController = UIHostingController(rootView: page)
                window.makeKeyAndVisible()

                let frames = { () -> [CGRect] in
                    [
                        self.frame(labelled: "server_auto_refresh", in: window),
                        self.frame(labelled: "source_incremental_scan", in: window),
                    ].compactMap { $0 }.filter { !$0.isEmpty }
                }
                try await waitUntil("\(size): refresh and scan are shown") { frames().count == 2 }
                XCTAssertEqual(setup.entry(), .available)
                XCTAssertNil(element(downloadID, in: window))
                XCTAssertNil(element(progressID, in: window))
                let shown = frames()
                for (index, frame) in shown.enumerated() {
                    XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(size): \(shown)")
                    XCTAssertLessThanOrEqual(frame.maxX, window.bounds.maxX, "\(size): \(shown)")
                    for other in shown.dropFirst(index + 1) {
                        // 紧挨着的两颗取整后可能差出不到一个点。
                        XCTAssertFalse(frame.insetBy(dx: 1, dy: 1).intersects(other), "\(size): \(shown)")
                    }
                }
                setup.manager.downloadForOffline(songs: setup.songs, ownerID: ownerID)
                defer { setup.manager.stopWholeSourceDownload(sourceID: source.id) }
                try await waitUntil("\(size): progress and stop are shown") {
                    element(progressID, in: window) != nil && element(downloadID, in: window) != nil
                }
                let stop = try XCTUnwrap(element(downloadID, in: window))
                XCTAssertEqual(stop.accessibilityLabel, String(localized: "source_cache_stop_action"))
                setup.manager.stopWholeSourceDownload(sourceID: source.id)
                try await waitUntil("\(size): the card returns to idle") {
                    element(downloadID, in: window) == nil && element(progressID, in: window) == nil
                }
            }
        }
    }
    #endif
}

/// 记下量了哪几个源,答事先给好的数;没给的当作目录答不出。
@MainActor
private final class StorageMeter {
    var answers: [String: Int64]
    var measured: [String] = []

    init(answers: [String: Int64]) { self.answers = answers }

    func measure(_ sourceID: String) async -> Int64? {
        measured.append(sourceID)
        return answers[sourceID]
    }
}

#if os(iOS)
@MainActor
@Observable
private final class PromptPagesModel {
    var showsDetail = false
    var showsFolder = false
    var showsEditor = false
    /// 此刻露在屏幕上的是哪几页。
    @ObservationIgnored var visible: Set<String> = []
    /// 详情页那一侧已经知道的那条提示。
    @ObservationIgnored var promptID: String?

    init() {}
}

/// 来源页、详情页、子文件夹和编辑页,只留下和弹提示有关的那部分。
private struct PromptPages: View {
    @Bindable var model: PromptPagesModel
    let flow: SourceOfflineDownloadFlow

    var body: some View {
        NavigationStack {
            page("list")
                .sourceOfflineDownloadPrompts(flow)
                .navigationDestination(isPresented: $model.showsDetail) {
                    page("detail")
                        .sheet(isPresented: $model.showsEditor) { page("editor") }
                        .navigationDestination(isPresented: $model.showsFolder) { page("folder") }
                        .sourceOfflineDownloadPrompts(flow)
                        .onChange(of: flow.prompt?.id) { _, id in model.promptID = id }
                }
        }
    }

    private func page(_ name: String) -> some View {
        Text(verbatim: name)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { model.visible.insert(name) }
            .onDisappear { model.visible.remove(name) }
    }
}
#endif

/// 确认框和结束提示里的话。
final class SourceOfflineDownloadTextTests: XCTestCase {
    private func result(
        requested: Int = 10, completed: Int, failed: Int = 0, stop: OfflineBatchStopReason? = nil,
        failures: [OfflineBatchFailureCategory: Int] = [:]
    ) -> OfflineDownloadBatchResult {
        var result = OfflineDownloadBatchResult(
            requestedCount: requested, completedCount: completed, failedCount: failed, inProgressCount: 0, byteCount: 4_096
        )
        result.stopReason = stop
        result.failureCounts = failures
        return result
    }

    private func message(_ result: OfflineDownloadBatchResult) -> String {
        SourceOfflineDownloadText.completionMessage(for: SourceOfflineDownloadCompletion(sourceName: "Attic NAS", result: result))
    }

    func testTitlesFollowTheResult() {
        XCTAssertEqual(
            SourceOfflineDownloadText.completionTitle(for: result(completed: 10)), String(localized: "source_cache_success_title")
        )
        XCTAssertEqual(
            SourceOfflineDownloadText.completionTitle(for: result(completed: 4, failed: 6)), String(localized: "source_cache_partial_title")
        )
        XCTAssertEqual(
            SourceOfflineDownloadText.completionTitle(for: result(completed: 0, failed: 10)), String(localized: "source_cache_failed_title")
        )
        XCTAssertEqual(
            SourceOfflineDownloadText.completionTitle(for: result(completed: 0, stop: .insufficientStorage)),
            String(localized: "source_cache_stopped_title")
        )
    }

    func testEachReasonForStoppingHasItsOwnMessage() {
        let reasons: [OfflineBatchStopReason] = [.insufficientStorage, .networkUnavailable, .sourceUnreachable, .sourceAuthentication]
        let messages = reasons.map { message(result(completed: 4, stop: $0)) }
        XCTAssertEqual(Set(messages).count, reasons.count)
        for message in messages { XCTAssertTrue(message.contains("Attic NAS"), message) }
    }

    func testAPartialResultListsItsFailures() {
        let plain = message(result(completed: 4, failed: 6))
        let explained = message(result(completed: 4, failed: 6, failures: [.connectivity: 5, .other: 1]))
        XCTAssertTrue(explained.hasPrefix(plain))
        XCTAssertGreaterThan(explained.count, plain.count)
        XCTAssertNil(SourceOfflineDownloadText.failureReasons([:]))
        XCTAssertNil(SourceOfflineDownloadText.failureReasons([.storage: 0]))
    }

    func testUnknownSizesAreSaidInsteadOfZero() {
        let unknown = SourceOfflineDownloadText.sizeDescription(knownBytes: 0, unknownCount: 7)
        XCTAssertTrue(unknown.contains("7"), unknown)
        XCTAssertEqual(
            SourceOfflineDownloadText.sizeDescription(knownBytes: 0, unknownCount: 0),
            ByteCountFormatter.string(fromByteCount: 0, countStyle: .file)
        )
        let both = SourceOfflineDownloadText.sizeDescription(knownBytes: 4_096, unknownCount: 7)
        XCTAssertTrue(both.contains(ByteCountFormatter.string(fromByteCount: 4_096, countStyle: .file)), both)
    }
}

/// 连接一直不返回,直到被取消:那一轮停在开头。
private actor HangingConnector: MusicSourceConnector {
    nonisolated let sourceID: String

    init(sourceID: String) { self.sourceID = sourceID }

    func connect() async throws {
        try await Task.sleep(for: .seconds(60))
        throw SourceError.timeout
    }
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.timeout }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw SourceError.timeout }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// 每次连接都要求重新登录:几首之后那一轮自己停下。`waitsForRelease`:放行之前先等着,那一轮停在开头。
private actor SignInRequiredConnector: MusicSourceConnector {
    nonisolated let sourceID: String
    private var isWaiting: Bool

    init(sourceID: String, waitsForRelease: Bool = false) {
        self.sourceID = sourceID
        isWaiting = waitsForRelease
    }

    func release() { isWaiting = false }

    func connect() async throws {
        while isWaiting { try await Task.sleep(for: .milliseconds(20)) }
        throw SourceError.authenticationFailed
    }
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { throw SourceError.authenticationFailed }
    func localURL(for path: String) async throws -> URL { throw SourceError.authenticationFailed }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        throw SourceError.authenticationFailed
    }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        throw SourceError.authenticationFailed
    }
}
