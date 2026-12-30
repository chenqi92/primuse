import CoreGraphics
import Foundation
import ImageIO
import PrimuseKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor
final class ShellSettingsSourcesRadioTests: XCTestCase {
    private final class SidebarStorage {
        var writes: [SidebarItem] = []
        var saved = SidebarItem.home { didSet { writes.append(saved) } }
    }

    func testSidebarChangesPageImmediatelyAndWritesOnlyFinalItemAfterSixtySelections() {
        let storage = SidebarStorage()
        let saved = Binding(get: { storage.saved }, set: { storage.saved = $0 })
        var choice = SidebarSelectionState()
        let entries: [SidebarItem] = [.librarySongs, .libraryGenres, .libraryPlaylists, .libraryFolders]
        for index in 0..<60 {
            let item = entries[index % entries.count]
            choice.select(item, stored: saved, afterTransition: true)
            XCTAssertEqual(choice.selection(stored: storage.saved), item)
        }
        XCTAssertTrue(storage.writes.isEmpty)
        choice.commit(to: saved)
        choice.commit(to: saved)
        XCTAssertEqual(storage.writes, [.libraryFolders])
        XCTAssertEqual(choice.selection(stored: storage.saved), .libraryFolders)
    }

    func testSidebarRoundTripExternalChangeAndSearchCancelObsoleteSaves() {
        let storage = SidebarStorage()
        let saved = Binding(get: { storage.saved }, set: { storage.saved = $0 })
        var choice = SidebarSelectionState()
        choice.select(.librarySongs, stored: saved, afterTransition: true)
        choice.select(.home, stored: saved, afterTransition: true)
        choice.commit(to: saved)
        XCTAssertTrue(storage.writes.isEmpty)

        choice.select(.libraryFolders, stored: saved, afterTransition: true)
        storage.saved = .settings
        XCTAssertEqual(choice.selection(stored: storage.saved), .settings)
        choice.commit(to: saved)
        XCTAssertEqual(storage.writes, [.settings])

        choice.select(.library, stored: saved, afterTransition: true)
        choice.select(.search, stored: saved)
        choice.commit(to: saved)
        XCTAssertNil(choice.pending)
        XCTAssertEqual(storage.writes, [.settings, .search])
    }

    // MARK: - SU-28: Minimal cold-launch deep link preservation

    func testMinimalLandingPagePreservesPendingDeepLinkOnColdLaunch() {
        let decision = MinimalLandingPagePolicy.resolve(
            selectedTab: 1,
            hasPendingLibraryDeepLink: true,
            topTabs: [.home, .music],
            minimalLibrarySection: .albums,
            mountedLibrarySection: nil,
            storedSection: .songs,
            isSectionAvailable: { _ in true }
        )
        XCTAssertEqual(decision, .preserveCurrent)
    }

    func testMinimalLandingPagePreservesHiddenTopTabDeepLinkBeforeMount() {
        // 小组件深链进电台，即使电台未显示在顶栏、且 LibraryView 尚未完成挂载也不应被覆写。
        let decision = MinimalLandingPagePolicy.resolve(
            selectedTab: 1,
            hasPendingLibraryDeepLink: false,
            topTabs: [.home, .music],
            minimalLibrarySection: .radio,
            mountedLibrarySection: nil,
            storedSection: .songs,
            isSectionAvailable: { $0 == .radio || $0 == .songs }
        )
        XCTAssertEqual(decision, .preserveCurrent)
    }

    func testMinimalLandingPageFallsBackToStoredSectionWithoutDeepLink() {
        let decision = MinimalLandingPagePolicy.resolve(
            selectedTab: 1,
            hasPendingLibraryDeepLink: false,
            topTabs: [.home, .music],
            minimalLibrarySection: nil,
            mountedLibrarySection: nil,
            storedSection: .albums,
            isSectionAvailable: { _ in true }
        )
        XCTAssertEqual(decision, .selectStored(.albums))

        let hiddenStored = MinimalLandingPagePolicy.resolve(
            selectedTab: 1,
            hasPendingLibraryDeepLink: false,
            topTabs: [.home],
            minimalLibrarySection: nil,
            mountedLibrarySection: nil,
            storedSection: .albums,
            isSectionAvailable: { _ in true }
        )
        XCTAssertEqual(hiddenStored, .selectLandingFallback)
    }

    // MARK: - SU-54: MinimalNavigationBars equatable identity

    func testMinimalNavigationBarsPreservesEquatableIdentityAcrossActionUpdates() {
        let initialSnapshot = MinimalNavigationTopSnapshot(
            page: .home,
            topTabs: [.home, .music],
            musicSections: [.songs, .albums],
            isTopHidden: false,
            isBatchSelectionActive: false,
            searchContext: nil
        )
        let state = MinimalNavigationChromeState(topSnapshot: initialSnapshot, isBottomVisible: false)
        let actions = MinimalNavigationChromeActions()
        let first = MinimalNavigationBars(state: state, actions: actions)

        var selectedTabs: [MinimalTopTab] = []
        actions.onSelectTab = { selectedTabs.append($0) }
        state.isBottomVisible = true
        let second = MinimalNavigationBars(state: state, actions: actions)

        XCTAssertEqual(first, second)
        second.actions.onSelectTab(.music)
        XCTAssertEqual(selectedTabs, [.music])
        XCTAssertTrue(first.state.isBottomVisible)

        let otherState = MinimalNavigationChromeState(topSnapshot: initialSnapshot, isBottomVisible: true)
        XCTAssertNotEqual(first, MinimalNavigationBars(state: otherState, actions: actions))
    }

    // MARK: - SU-30: Chained companion asset download prompts

    func testCompanionAssetFlowDefersCellularPromptAfterLimitAlertAndNeverLocksPlan() async throws {
        let flow = CompanionAssetDownloadFlow()
        flow.promptTransitionDelay = .milliseconds(25)
        flow.isExpensiveNetwork = { true }

        let song = Song(
            id: "s-1", title: "Track", fileFormat: .flac, filePath: "/track.flac", sourceID: "src-1"
        )
        flow.plan = SourceManager.CompanionAssetPlan(
            coverGroups: [[song]],
            lyricsSongs: [song],
            existingCoverCount: 0,
            existingCoverBytes: 0
        )
        flow.promptStage = .limit
        XCTAssertTrue(flow.showsLimitPrompt)
        XCTAssertFalse(flow.showsCellularPrompt)

        // Alert 1 按钮触发切往蜂窝确认：先进入过渡态，避免与 Alert 1 退场碰撞。
        flow.keepLimitAndContinue()
        XCTAssertEqual(flow.promptStage, .awaitingCellular)
        XCTAssertFalse(flow.showsLimitPrompt)
        XCTAssertFalse(flow.showsCellularPrompt)
        XCTAssertNotNil(flow.plan)

        // SwiftUI 关闭 Alert 1 时回写 showsLimitPrompt = false，不应把等待中的 plan 清掉。
        flow.showsLimitPrompt = false
        XCTAssertEqual(flow.promptStage, .awaitingCellular)
        XCTAssertNotNil(flow.plan)

        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(flow.promptStage, .cellular)
        XCTAssertTrue(flow.showsCellularPrompt)

        // 用户关闭或取消蜂窝弹窗后，plan 必须清空，避免永久锁死后续点击。
        flow.showsCellularPrompt = false
        XCTAssertEqual(flow.promptStage, .none)
        XCTAssertNil(flow.plan)
    }

    func testCancellingTheCompanionAssetFlowClearsAwaitingTransition() async throws {
        let flow = CompanionAssetDownloadFlow()
        flow.promptTransitionDelay = .milliseconds(100)
        flow.isExpensiveNetwork = { true }
        let song = Song(
            id: "s-2", title: "Track 2", fileFormat: .flac, filePath: "/track2.flac", sourceID: "src-1"
        )
        flow.plan = SourceManager.CompanionAssetPlan(
            coverGroups: [[song]],
            lyricsSongs: [],
            existingCoverCount: 0,
            existingCoverBytes: 0
        )
        flow.promptStage = .limit
        flow.keepLimitAndContinue()
        XCTAssertEqual(flow.promptStage, .awaitingCellular)

        flow.cancel()
        XCTAssertEqual(flow.promptStage, .none)
        XCTAssertNil(flow.plan)

        try await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(flow.promptStage, .none)
        XCTAssertFalse(flow.showsCellularPrompt)
    }

    // MARK: - SU-32: Trusted domains deletion bounds

    func testTrustedDomainDeletionFiltersOutOfBoundsOffsets() {
        let domains = ["a.example.com", "b.example.com"]
        let resolved = TrustedDomainDeletionPolicy.domains(in: domains, at: IndexSet([0, 2, 10]))
        XCTAssertEqual(resolved, ["a.example.com"])
        XCTAssertEqual(TrustedDomainDeletionPolicy.domains(in: [], at: IndexSet(integer: 0)), [])
    }

    // MARK: - SU-34: Scraper edit validation & atomic multi-config rejection

    func testScraperEditValidationRejectsInvalidAndMultiConfigWithoutPersisting() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("scraper-edit-multi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ScraperConfigStore(configDirectory: root)
        let firstID = "test-edit-multi-a"
        let secondID = "test-edit-multi-b"

        XCTAssertThrowsError(
            try ScraperEditValidationPolicy.validateAndImport(
                json: "{ invalid json",
                originalConfigID: firstID,
                store: store
            )
        ) { error in
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }

        let multiJSON = """
        [
          {
            "id": "\(firstID)",
            "name": "First",
            "version": 1,
            "capabilities": ["lyrics"],
            "search": { "url": "https://example.com/search", "method": "GET", "rule": { "format": "json", "array": true, "fields": { "id": { "value": "1" } } } }
          },
          {
            "id": "\(secondID)",
            "name": "Second",
            "version": 1,
            "capabilities": ["lyrics"],
            "search": { "url": "https://example.com/search", "method": "GET", "rule": { "format": "json", "array": true, "fields": { "id": { "value": "2" } } } }
          }
        ]
        """

        XCTAssertThrowsError(
            try ScraperEditValidationPolicy.validateAndImport(
                json: multiJSON,
                originalConfigID: firstID,
                store: store
            )
        )
        // 多条配置在预览阶段就被拦下，不得写入本地配置表。
        XCTAssertNil(store.config(for: firstID))
        XCTAssertNil(store.config(for: secondID))
    }

    func testScraperEditValidationSavesSingleConfigAndTracksRenamedID() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("scraper-edit-single-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ScraperConfigStore(configDirectory: root)
        let originalID = "test-edit-old"
        let renamedID = "test-edit-new"

        let singleJSON = """
        {
          "id": "\(renamedID)",
          "name": "Renamed Scraper",
          "version": 1,
          "capabilities": ["lyrics"],
          "search": { "url": "https://example.com/search", "method": "GET", "rule": { "format": "json", "array": true, "fields": { "id": { "value": "1" } } } }
        }
        """

        let result = try ScraperEditValidationPolicy.validateAndImport(
            json: singleJSON,
            originalConfigID: originalID,
            store: store
        )
        XCTAssertEqual(result.savedConfig.id, renamedID)
        XCTAssertEqual(result.replacedConfigID, originalID)
        XCTAssertNotNil(store.config(for: renamedID))

        let sameIDResult = try ScraperEditValidationPolicy.validateAndImport(
            json: singleJSON,
            originalConfigID: renamedID,
            store: store
        )
        XCTAssertNil(sameIDResult.replacedConfigID)
    }

    // MARK: - SU-35: Ordered storage size refresh gate

    func testOrderedRefreshGateRejectsStaleGenerations() {
        var gate = OrderedRefreshGate()
        let first = gate.begin()
        XCTAssertTrue(gate.isCurrent(first))

        let second = gate.begin()
        XCTAssertFalse(gate.isCurrent(first))
        XCTAssertTrue(gate.isCurrent(second))
    }

    // MARK: - SU-38: Live source validation after async HTTP trust wait

    func testSourceLiveActionPolicyRejectsDeletedDisabledAndHiddenSources() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("source-live-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SourcesStore(storageDirectoryURL: dir)
        let source = MusicSource(
            id: "src-http-1",
            name: "Home NAS",
            type: .webdav,
            host: "192.168.1.10",
            useSsl: false,
            authType: .none
        )
        store.add(source)

        // 正常启用源可操作，且地址更新后取回的是最新快照而非旧拷贝。
        store.update(source.id) { $0.host = "192.168.1.99" }
        let refreshed = SourceLiveActionPolicy.actionableSource(id: source.id, in: store)
        XCTAssertEqual(refreshed?.host, "192.168.1.99")

        // 处于 4 秒撤销删除窗口内时不可操作。
        XCTAssertNil(SourceLiveActionPolicy.actionableSource(
            id: source.id,
            in: store,
            optimisticallyHiddenIDs: [source.id]
        ))

        // 停用后不可操作。
        store.setEnabledOnThisDevice(source.id, false)
        XCTAssertNil(SourceLiveActionPolicy.actionableSource(id: source.id, in: store))

        // 重新启用后恢复，软删后再次拒绝。
        store.setEnabledOnThisDevice(source.id, true)
        XCTAssertNotNil(SourceLiveActionPolicy.actionableSource(id: source.id, in: store))
        store.remove(id: source.id)
        XCTAssertNil(SourceLiveActionPolicy.actionableSource(id: source.id, in: store))
    }

    // MARK: - SU-06: Mutually exclusive delete confirmation dialog host

    func testRadioDeleteDialogHostIsStrictlyExclusiveAcrossShellModes() {
        XCTAssertEqual(RadioDeleteDialogHost.resolve(isMinimalRoot: true, hasVerticalBar: false), .minimalHeader)
        XCTAssertEqual(RadioDeleteDialogHost.resolve(isMinimalRoot: true, hasVerticalBar: true), .minimalHeader)
        XCTAssertEqual(RadioDeleteDialogHost.resolve(isMinimalRoot: false, hasVerticalBar: false), .toolbarMenu)
        XCTAssertEqual(RadioDeleteDialogHost.resolve(isMinimalRoot: false, hasVerticalBar: true), .page)
    }

    // MARK: - SU-40: Radio organize selection reconciliation & swipe-delete policy

    func testRadioOrganizeSelectionPolicyReconcilesHiddenSelectionsAndBounds() {
        let localA = RadioStation(id: "a", name: "Alpha", streamURL: "https://a.example/live.mp3")
        let localB = RadioStation(id: "b", name: "Beta", streamURL: "https://b.example/live.mp3")
        var mirror = RadioStation(id: "m", name: "Mirror", streamURL: "https://m.example/live.mp3")
        mirror.sourceID = "srv-1"
        mirror.serverStationID = "srv-station-1"
        var subscribed = RadioStation(id: "sub", name: "Sub", streamURL: "https://sub.example/live.mp3")
        subscribed.subscriptionID = "feed-1"
        subscribed.subscriptionEntryKey = "entry-1"
        XCTAssertTrue(mirror.isServerMirror)
        XCTAssertTrue(subscribed.isSubscribed)

        let visible = [localB, mirror, subscribed]
        let visibleIDs = Set(visible.map(\.id))

        // 筛选切换后裁掉已不可见的 "a"。
        let rawSelection: Set<String> = ["a", "b", "m", "sub"]
        XCTAssertEqual(
            RadioOrganizeSelectionPolicy.reconcile(selection: rawSelection, visibleIDs: visibleIDs),
            ["b", "m", "sub"]
        )

        // 即使原始 selection 还含隐藏项，当前可见集已全部包含时也应识别为全选，再点即取消全选。
        XCTAssertTrue(RadioOrganizeSelectionPolicy.isAllSelected(selection: rawSelection, visibleIDs: visibleIDs))
        XCTAssertEqual(RadioOrganizeSelectionPolicy.toggleSelectAll(selection: rawSelection, visibleIDs: visibleIDs), [])
        XCTAssertFalse(RadioOrganizeSelectionPolicy.isAllSelected(selection: rawSelection, visibleIDs: []))

        // 置顶仅包含可见且非服务器镜像的已选电台（排除隐藏的 "a" 与镜像 "m"）。
        XCTAssertEqual(
            RadioOrganizeSelectionPolicy.pinnableStationIDs(in: visible, selection: rawSelection),
            ["b", "sub"]
        )

        // 左滑删除：普通电台直接删，订阅电台走确认，镜像与越界下标忽略。
        XCTAssertEqual(
            RadioOrganizeSelectionPolicy.swipeDeletePlan(offsets: IndexSet(integer: 0), visibleStations: visible),
            .deleteImmediately(ids: ["b"])
        )
        XCTAssertEqual(
            RadioOrganizeSelectionPolicy.swipeDeletePlan(offsets: IndexSet(integer: 1), visibleStations: visible),
            .none
        )
        XCTAssertEqual(
            RadioOrganizeSelectionPolicy.swipeDeletePlan(offsets: IndexSet(integer: 2), visibleStations: visible),
            .confirmSubscribed(subscribed)
        )
        XCTAssertEqual(
            RadioOrganizeSelectionPolicy.swipeDeletePlan(offsets: IndexSet([0, 2, 99]), visibleStations: visible),
            .confirmBatch([localB, subscribed])
        )
    }

    // MARK: - SU-41: Radio logo off-main processing and preview decode

    func testRadioLogoProcessorAndEditorPreviewDecodeOffMainThread() async throws {
        let pngData = try makeSamplePNGData(width: 64, height: 64)
        let processed = await Task.detached(priority: .userInitiated) {
            RadioLogoProcessor.process(pngData)
        }.value
        let logoBytes = try XCTUnwrap(processed)
        XCTAssertLessThanOrEqual(logoBytes.count, RadioStationValidation.maximumLogoBytes)

        let preview = await Task.detached(priority: .userInitiated) {
            RadioEditorArtwork.decodePreview(logoBytes)
        }.value
        let unwrappedPreview = try XCTUnwrap(preview)
        XCTAssertNotNil(unwrappedPreview.image.value)

        let invalid = await Task.detached(priority: .userInitiated) {
            RadioLogoProcessor.process(Data("not-an-image".utf8))
        }.value
        XCTAssertNil(invalid)
    }

    private func makeSamplePNGData(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "Test", code: 1)
        }
        context.setFillColor(red: 0.15, green: 0.45, blue: 0.85, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = context.makeImage() else {
            throw NSError(domain: "Test", code: 2)
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "Test", code: 3)
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "Test", code: 4)
        }
        return data as Data
    }
}
