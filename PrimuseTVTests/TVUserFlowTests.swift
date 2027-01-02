#if os(tvOS)
import CloudKit
import Foundation
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import PrimuseTV

@MainActor
final class TVSettingsStackBudgetTests: XCTestCase {
    func testMenuFromBuildNotesReturnsToSettings() {
        let state = TVSettingsPageState()
        state.showsBuildNotes = true
        XCTAssertTrue(state.hasOpenSubpage)
        state.closeTopmostSubpage()
        XCTAssertFalse(state.showsBuildNotes)
        XCTAssertFalse(state.hasOpenSubpage)
    }

    func testSettingsBodyLeavesRoomForSwiftUIOnDeviceStack() {
        // tvOS devices have a roughly 1 MiB main stack; nested builders need
        // room for several copies as well as Swift's type metadata lookup.
        // The page shell and the largest category panes are measured separately.
        let bodies: [(name: String, bytes: Int)] = [
            ("TVSettingsView", MemoryLayout<TVSettingsView.Body>.size),
            ("TVSettingsPlaybackPane", MemoryLayout<TVSettingsPlaybackPane.Body>.size),
            ("TVSettingsLyricsPane", MemoryLayout<TVSettingsLyricsPane.Body>.size),
            ("TVSettingsLibraryPane", MemoryLayout<TVSettingsLibraryPane.Body>.size),
        ]
        for body in bodies {
            print("\(body.name).Body size: \(body.bytes) bytes")
            XCTAssertLessThan(body.bytes, 16 * 1024, body.name)
        }
    }

    func testSectionDefersContentUntilItsOwnBodyIsEvaluated() {
        var evaluations = 0
        let section = TVSettingsSection("Settings") {
            let _ = evaluations += 1
            Text("Setting")
        }
        XCTAssertEqual(evaluations, 0)
        withExtendedLifetime(section.body) {
            XCTAssertEqual(evaluations, 1)
        }
    }

    /// Settings are split into categories that are rebuilt one at a time. The conditional rows of the
    /// playback category (replay gain mode and preamp, smart rewind limit) and of the lyrics category
    /// (translation preferences, romanization languages and method, interlude "always", wave feel) must still
    /// follow their settings while the deferred sections are already on screen.
    func testOpeningSettingsRepeatedlyUpdatesConditionalRows() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVSettingsRendering-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "TVSettingsRendering.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: CloudSyncChannel.masterDefaultsKey)
        let replayGain = TVReplayGainSettings.shared
        let translation = LyricsTranslationSettingsStore.shared
        let romanization = LyricsRomanizationSettingsStore.shared
        let saved = (replayGain.enabled, translation.isEnabled, romanization.isAutoGenerationEnabled)
        defer {
            replayGain.enabled = saved.0
            translation.isEnabled = saved.1
            romanization.isAutoGenerationEnabled = saved.2
        }
        func showConditionalRows(_ shown: Bool) {
            replayGain.enabled = shown
            translation.isEnabled = shown
            romanization.isAutoGenerationEnabled = shown
            defaults.set(shown, forKey: TVStore.spokenWordSmartRewindEnabledKey)
            defaults.set(shown, forKey: PlayerAppearancePreferences.showsLyricsInterludeKey)
            defaults.set(shown, forKey: LyricSyllableWavePolicy.preferenceKey)
        }

        let library = MusicLibrary.makePreparing(storageDirectory: directory)
        let store = TVStore(sourcesStore: SourcesStore(storageDirectoryURL: directory), library: library,
                            defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        let appearance = TVAppearanceState(defaults: defaults)
        let intelligence = MusicIntelligenceService()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
            store.engine.stop()
        }

        for category in [TVSettingsCategory.playback, .lyrics] {
            showConditionalRows(false)
            let presentation = SettingsPresentation()
            let settings = AnyView(TVSettingsView(initialCategory: category).environment(store).environment(appearance)
                .environment(intelligence).environment(TVThemeState.shared).defaultAppStorage(defaults))
            let host = UIHostingController(rootView: SettingsPresenter(presentation: presentation, settings: settings))
            window.rootViewController = host
            window.makeKeyAndVisible()

            for pass in 0..<3 {
                presentation.isPresented = true
                host.view.frame = window.bounds
                try await settle(host)
                let presented = try XCTUnwrap(host.presentedViewController)
                try await settle(presented)
                let scroll = try XCTUnwrap(rowsScrollView(in: presented.view), "\(category)")
                if pass == 0 {
                    let collapsedHeight = scroll.contentSize.height
                    showConditionalRows(true)
                    try await settle(presented)
                    XCTAssertGreaterThan(scroll.contentSize.height, collapsedHeight + 100,
                                         "Deferred sections in \(category) must still observe conditional settings")
                }
                appearance.select(pass == 1 ? .light : .dark)
                // The scroll view keeps the vertical safe area as content inset; scroll within it.
                let inset = scroll.adjustedContentInset
                let restingTop = CGPoint(x: 0, y: -inset.top)
                scroll.setContentOffset(
                    CGPoint(x: 0, y: max(-inset.top, scroll.contentSize.height - scroll.bounds.height + inset.bottom)),
                    animated: false
                )
                try await settle(presented)
                if pass == 0 {
                    let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
                    let image = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                    let attachment = XCTAttachment(image: image)
                    attachment.name = "Settings \(category) expanded - bottom"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                    scroll.setContentOffset(restingTop, animated: false)
                    try await settle(presented)
                    let top = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                    let topAttachment = XCTAttachment(image: top)
                    topAttachment.name = "Settings \(category) expanded - top"
                    topAttachment.lifetime = .keepAlways
                    add(topAttachment)
                }
                presentation.isPresented = false
                try await settle(host)
                XCTAssertNil(host.presentedViewController)
            }
            host.dismiss(animated: false)
        }
    }

    private final class SettingsPresentation: ObservableObject {
        @Published var isPresented = false
    }

    private struct SettingsPresenter: View {
        @ObservedObject var presentation: SettingsPresentation
        let settings: AnyView

        var body: some View {
            Color.clear.fullScreenCover(isPresented: $presentation.isPresented) { settings }
                .transaction { $0.disablesAnimations = true }
        }
    }

    private func settle(_ host: UIViewController) async throws {
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        host.view.layoutIfNeeded()
    }

    /// Settings scroll in two places: the category column on the left and the rows of the selected
    /// category in the middle. The rows are the rightmost scroll view.
    private func rowsScrollView(in view: UIView) -> UIScrollView? {
        scrollViews(in: view).max {
            $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX
        }
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        var found: [UIScrollView] = []
        if let scroll = view as? UIScrollView { found.append(scroll) }
        for subview in view.subviews { found += scrollViews(in: subview) }
        return found
    }
}

final class TVUserFlowPolicyTests: XCTestCase {
    // 电视端选目录与手机、Mac 共用 PrimuseKit 的 SourceDirectorySelectionPolicy。
    func testScanSelectionDropsNestedRootsBeforeNetworkTraversal() {
        XCTAssertEqual(
            SourceDirectorySelectionPolicy.normalizedSelections([
                "/Music/Albums/Live",
                "/Music",
                "/Music/Albums",
                "/Podcasts",
                "/Podcasts/2026/",
            ], for: .smb),
            ["/Music", "/Podcasts"]
        )
    }

    func testRootScanSelectionDominatesEveryChild() {
        XCTAssertEqual(
            SourceDirectorySelectionPolicy.normalizedSelections(["/Music", "/", "Radio"], for: .smb),
            ["/"]
        )
    }

    func testFolderAddedUnderSelectedParentReadsAsIncluded() {
        XCTAssertEqual(
            SourceDirectorySelectionPolicy.selectionState(
                of: "/Music/New",
                in: ["/Music"],
                ancestors: ["/", "/Music"],
                for: .smb
            ),
            .included(by: "/Music")
        )
        XCTAssertEqual(
            SourceDirectorySelectionPolicy.selectionState(of: "/New", in: ["/"], for: .synology),
            .included(by: "/")
        )
    }

    func testTVEditPolicyAllowsCloudDrivesS3AndAddressSourcesButNotOAuthServers() {
        // 网盘在电视上也能改名字、iCloud 同步和令牌,用 OAuth 登录的也一样。
        var cloud = MusicSource(name: "Cloud", type: .oneDrive)
        cloud.authType = .oauth
        var s3 = MusicSource(name: "S3", type: .s3)
        s3.authType = .password
        // 要填地址的服务器换成 OAuth 登录时,电视上改不了(没有地方重新授权)。
        var server = MusicSource(name: "Server", type: .jellyfin)
        server.authType = .oauth

        XCTAssertTrue(TVSourceEditPolicy.canEdit(cloud))
        XCTAssertTrue(TVSourceEditPolicy.canEdit(s3))
        XCTAssertFalse(TVSourceEditPolicy.canEdit(server))
    }

    func testTVS3PathPolicyPreservesLeadingAndTrailingSpaces() {
        XCTAssertEqual(TVS3PathPolicy.browsePath(forKey: " Intro .flac "), "/ Intro .flac ")
        XCTAssertEqual(TVS3PathPolicy.prefix(for: "/2 mock Crew "), "2 mock Crew /")
        XCTAssertEqual(TVS3PathPolicy.prefix(for: "/"), "")
    }

    func testTVEditPolicyAllowsAddressBackedAPIKeySource() {
        var jellyfin = MusicSource(name: "Jellyfin", type: .jellyfin)
        jellyfin.authType = .apiKey

        XCTAssertTrue(TVSourceEditPolicy.canEdit(jellyfin))
    }

    func testCountFormattingUsesRequestedLocale() {
        XCTAssertEqual(TVFmt.count(12_345, locale: Locale(identifier: "de_DE")), "12.345")
        XCTAssertEqual(TVFmt.count(12_345, locale: Locale(identifier: "en_US")), "12,345")
    }
}

@MainActor
final class TVLibraryInsightEditingTests: XCTestCase {
    private var subjects: [LibraryInsightSubject] {
        [
            .album(title: "Placeholder Waltz", artist: "Kieran Vale", year: 1957, genres: [], tracks: []),
            .artist(name: "Kieran Vale", genres: [], albums: [], tracks: [])
        ]
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVLibraryInsightEditingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testManualAlbumAndArtistIntrosSurviveReloadWithoutAI() async throws {
        let directory = try makeDirectory()
        let library = MusicLibrary(storageDirectory: directory)
        let store = LibraryInsightStore()
        for subject in subjects {
            store.saveEdit(subject, summary: "  A personal introduction.\n\nSecond paragraph.  ",
                           tags: LibraryInsightEditing.tags(fromText: "Jazz，Hard bop、Jazz"),
                           aiDraft: nil, library: library)
        }
        guard case .success = await library.persistNowAndWait() else {
            return XCTFail("The edited introductions did not persist")
        }
        let reopened = MusicLibrary(storageDirectory: directory)
        for subject in subjects {
            let record = try XCTUnwrap(store.record(for: subject, in: reopened))
            XCTAssertEqual(record.kind, subject.kind)
            XCTAssertEqual(record.summary, "A personal introduction.\n\nSecond paragraph.")
            XCTAssertEqual(record.tags, ["Jazz", "Hard bop"])
            XCTAssertTrue(record.isUserEdited)
            XCTAssertTrue(record.isWorthKeeping)
        }
    }

    func testEditingGeneratedIntrosPreservesTagsAndMarksUserContent() async throws {
        let directory = try makeDirectory()
        let library = MusicLibrary(storageDirectory: directory)
        let store = LibraryInsightStore()
        for subject in subjects {
            let previous = LibraryInsightRecord(
                id: store.recordID(for: subject), kind: subject.kind,
                albumTitle: subject.albumTitle, artistName: subject.artistName,
                summary: "Generated introduction", tags: ["Jazz"], aiKnown: true,
                aiProviderName: "Test", isUserEdited: false, updatedAt: Date()
            )
            library.saveLibraryInsightRecord(previous)
            store.saveEdit(subject, summary: previous.summary, tags: previous.tags, aiDraft: nil, library: library)
            XCTAssertEqual(store.record(for: subject, in: library), previous)
            store.saveEdit(subject, summary: "My revised introduction", tags: previous.tags, aiDraft: nil, library: library)
            let edited = try XCTUnwrap(store.record(for: subject, in: library))
            XCTAssertEqual(edited.summary, "My revised introduction")
            XCTAssertEqual(edited.tags, ["Jazz"])
            XCTAssertTrue(edited.isUserEdited)
            XCTAssertTrue(edited.isWorthKeeping)
            XCTAssertGreaterThan(edited.updatedAt, previous.updatedAt)
        }
        _ = await library.persistNowAndWait()
    }

    func testClearingBothFieldsLeavesDeletionForSync() async throws {
        let directory = try makeDirectory()
        let library = MusicLibrary(storageDirectory: directory)
        let store = LibraryInsightStore()
        for subject in subjects {
            store.saveEdit(subject, summary: "My introduction", tags: ["Jazz"], aiDraft: nil, library: library)
            store.saveEdit(subject, summary: " \n ", tags: [], aiDraft: nil, library: library)
            XCTAssertNil(store.record(for: subject, in: library))
            XCTAssertTrue(try XCTUnwrap(library.storedLibraryInsightRecord(id: store.recordID(for: subject))).isDeleted)
        }
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Deletion did not persist") }
        let reopened = MusicLibrary(storageDirectory: directory)
        for subject in subjects {
            XCTAssertNil(store.record(for: subject, in: reopened))
        }
    }

    /// 和电视冷启动走同一条路。`suite` 是系统清 Caches 时不会动的偏好设置;换一个空目录就是清过之后的样子。
    private func launch(_ directory: URL, suite: String) async throws -> MusicLibrary {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let library = MusicLibrary.makePreparing(storageDirectory: directory)
        library.libraryInsightRecovery = LibraryInsightRecovery(defaults: defaults, domain: suite, key: "insights")
        await library.publishAsync(await MusicLibrary.prepareStartup(storageDirectory: directory))
        XCTAssertTrue(library.isReady)
        return library
    }

    private func makeDefaultsSuite() -> String {
        let suite = "TVLibraryInsightEditingTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return suite
    }

    func testManualIntrosAndDeletionsSurviveASystemCachePurge() async throws {
        let suite = makeDefaultsSuite()
        let store = LibraryInsightStore()
        let (album, artist) = (subjects[0], subjects[1])
        let before = try await launch(makeDirectory(), suite: suite)
        for subject in subjects {
            store.saveEdit(subject, summary: "Written on the TV.", tags: ["Jazz"], aiDraft: nil, library: before)
        }
        store.remove(artist, library: before)
        _ = await before.persistNowAndWait()

        let purged = try makeDirectory()
        let after = try await launch(purged, suite: suite)
        let restored = try XCTUnwrap(store.record(for: album, in: after))
        XCTAssertEqual(restored.summary, "Written on the TV.")
        XCTAssertEqual(restored.tags, ["Jazz"])
        XCTAssertTrue(restored.isUserEdited)
        XCTAssertNil(store.record(for: artist, in: after))
        XCTAssertTrue(try XCTUnwrap(after.storedLibraryInsightRecord(id: store.recordID(for: artist))).isDeleted)

        // 放回来的也重新写进了曲库快照,不是每次都靠备份。
        guard case .success = await after.persistNowAndWait() else { return XCTFail("Restored introductions did not persist") }
        XCTAssertEqual(store.record(for: album, in: MusicLibrary(storageDirectory: purged))?.summary, "Written on the TV.")
    }

    func testRestoredIntrosNeverOverrideANewerSyncedVersion() async throws {
        let suite = makeDefaultsSuite()
        let store = LibraryInsightStore()
        let (album, artist) = (subjects[0], subjects[1])
        func version(_ subject: LibraryInsightSubject, _ summary: String, _ offset: TimeInterval) -> LibraryInsightRecord {
            LibraryInsightRecord(id: store.recordID(for: subject), kind: subject.kind, albumTitle: subject.albumTitle,
                                 artistName: subject.artistName, summary: summary, tags: [], isUserEdited: true,
                                 updatedAt: Date(timeIntervalSinceReferenceDate: 800_000_000 + offset))
        }
        let tv = try await launch(makeDirectory(), suite: suite)
        tv.saveLibraryInsightRecord(version(album, "TV words", 100))
        tv.saveLibraryInsightRecord(version(artist, "TV words", 100))

        // 手机快照里:专辑的更新,艺人的更旧。
        let synced = try makeDirectory()
        let phone = MusicLibrary(storageDirectory: synced)
        phone.saveLibraryInsightRecord(version(album, "Newer phone words", 200))
        phone.saveLibraryInsightRecord(version(artist, "Older phone words", 50))
        guard case .success = await phone.persistNowAndWait() else { return XCTFail("Phone fixture did not persist") }
        let merged = try await launch(synced, suite: suite)
        XCTAssertEqual(store.record(for: album, in: merged)?.summary, "Newer phone words")
        XCTAssertEqual(store.record(for: artist, in: merged)?.summary, "TV words")

        // 之后再被清一次,回来的是两边合并后的结果。
        let after = try await launch(makeDirectory(), suite: suite)
        XCTAssertEqual(store.record(for: album, in: after)?.summary, "Newer phone words")
        XCTAssertEqual(store.record(for: artist, in: after)?.summary, "TV words")
    }

    /// Caches 清掉之后,备份放回来的和 iCloud 送来的并在一起:别的设备后来改的、删的算数,电视上写的照样传得上去。
    func testIntrosFromThisTVAndFromICloudMeetAfterACachePurge() async throws {
        let suite = makeDefaultsSuite()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let insights = LibraryInsightStore()
        func makeSync(_ library: MusicLibrary, _ directory: URL) -> CloudKitSyncService {
            let sync = CloudKitSyncService(
                library: library, sourcesStore: SourcesStore(storageDirectoryURL: directory),
                radioStationsStore: RadioStationsStore(storeURL: directory.appendingPathComponent("radio.json")),
                scraperSettingsStore: ScraperSettingsStore(defaults: defaults)
            )
            sync.libraryInsightSync = LibraryInsightSyncState(
                ledger: LibraryInsightSyncLedger(), ledgerURL: directory.appendingPathComponent("insight-ledger.json")
            )
            return sync
        }
        func record(_ id: String, from sync: CloudKitSyncService) throws -> CKRecord {
            let outcome = sync.recordBuildOutcomeForTesting(
                recordType: CloudKitSyncService.RecordType.libraryReview,
                localID: try XCTUnwrap(LibraryInsightCloudRecord.key(for: id))
            )
            guard case .built(let record) = outcome else { throw CocoaError(.fileNoSuchFile) }
            sync.acknowledgeLibraryInsight(record)
            return record
        }
        let albums = (0..<3).map {
            LibraryInsightSubject.album(title: "Placeholder \($0) \(suite)", artist: "Kieran Vale", year: nil, genres: [], tracks: [])
        }
        let ids = albums.map { insights.recordID(for: $0) }
        let first = try await launch(makeDirectory(), suite: suite)
        for album in albums { insights.saveEdit(album, summary: "Written on the TV", tags: [], aiDraft: nil, library: first) }

        // 手机收到前两份,改了一份、删了一份;第三份还没传成电视就被清了。
        let phoneDirectory = try makeDirectory()
        let phone = MusicLibrary(storageDirectory: phoneDirectory)
        let phoneSync = makeSync(phone, phoneDirectory)
        let firstSync = makeSync(first, try makeDirectory())
        await phoneSync.receiveFetchedRecordsForTesting([try record(ids[0], from: firstSync), try record(ids[1], from: firstSync)])
        insights.saveEdit(albums[0], summary: "Edited on the phone", tags: [], aiDraft: nil, library: phone)
        insights.remove(albums[1], library: phone)
        let fromPhone = [try record(ids[0], from: phoneSync), try record(ids[1], from: phoneSync)]

        let purged = try makeDirectory()
        let after = try await launch(purged, suite: suite)
        let sync = makeSync(after, purged)
        XCTAssertEqual(insights.record(for: albums[1], in: after)?.summary, "Written on the TV")
        await sync.receiveFetchedRecordsForTesting(fromPhone)
        XCTAssertEqual(insights.record(for: albums[0], in: after)?.summary, "Edited on the phone")
        XCTAssertNil(insights.record(for: albums[1], in: after))
        XCTAssertEqual(insights.record(for: albums[2], in: after)?.summary, "Written on the TV")
        XCTAssertEqual(sync.libraryInsightSyncPlan().uploads.filter(ids.contains), [ids[2]])
    }

    func testIntrosWrittenBeforeTheUpdateAreProtectedOnFirstLaunch() async throws {
        let suite = makeDefaultsSuite()
        let store = LibraryInsightStore()
        let directory = try makeDirectory()
        let old = MusicLibrary(storageDirectory: directory)
        store.saveEdit(subjects[0], summary: "From the older version.", tags: [], aiDraft: nil, library: old)
        guard case .success = await old.persistNowAndWait() else { return XCTFail("Legacy fixture did not persist") }

        let updated = try await launch(directory, suite: suite)
        XCTAssertEqual(store.record(for: subjects[0], in: updated)?.summary, "From the older version.")
        let after = try await launch(makeDirectory(), suite: suite)
        XCTAssertEqual(store.record(for: subjects[0], in: after)?.summary, "From the older version.")
    }

    func testEditorPrefillsBothFieldsAndKeepsUnsavedTypingLocal() async throws {
        let directory = try makeDirectory()
        let library = MusicLibrary(storageDirectory: directory)
        let store = LibraryInsightStore()
        for subject in subjects {
            store.saveEdit(subject, summary: "First paragraph.\n\nSecond paragraph.", tags: ["Jazz", "Hard bop"],
                           aiDraft: nil, library: library)
            _ = await library.persistNowAndWait()
            let record = try XCTUnwrap(store.record(for: subject, in: library))
            let controller = UIHostingController(rootView: AnyView(TVLibraryInsightEditor(subject: subject, record: record, library: library)))
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            window.rootViewController = controller
            window.isHidden = false
            defer {
                controller.rootView = AnyView(EmptyView())
                window.isHidden = true
                window.rootViewController = nil
            }
            controller.view.frame = window.bounds
            controller.view.layoutIfNeeded()
            await Task.yield()
            controller.view.layoutIfNeeded()
            let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
            let image = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            let attachment = XCTAttachment(image: image)
            attachment.name = "TV \(subject.kind.rawValue) intro editor"
            attachment.lifetime = .keepAlways
            add(attachment)
            let fields = textFields(in: controller.view)
            XCTAssertEqual(fields.count, 2)
            let summary = try XCTUnwrap(fields.first { $0.text?.contains("First paragraph.") == true },
                                       "Text field values: \(fields.map { $0.text ?? "nil" })")
            XCTAssertTrue(summary.text?.contains("Second paragraph.") == true)
            XCTAssertTrue(fields.contains { $0.text == "Jazz, Hard bop" })
            summary.text = "Unsaved draft"
            summary.sendActions(for: .editingChanged)
            await Task.yield()
            XCTAssertEqual(store.record(for: subject, in: library), record)
            controller.rootView = AnyView(EmptyView())
            controller.view.layoutIfNeeded()
            window.isHidden = true
            window.rootViewController = nil
            await Task.yield()
        }
    }

    private func textFields(in view: UIView) -> [UITextField] {
        (view as? UITextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
    }
}

@MainActor
final class TVListeningReturnRenderingTests: XCTestCase {
    func testSettingsModalDismissalKeepsSettingsAndLeftwardSweep() {
        // 关闭设置弹层时,若焦点仍在设置按钮上,不应被重设为当前 tab。
        XCTAssertNil(
            TVTabFocusSelectionPolicy.restoredFocusAfterSuppression(
                active: .search,
                focused: .settings,
                suppressedActive: .search,
                suppressedFocused: .settings
            )
        )
        // 弹层恢复期间用户向左连按到迷你播放器或中间的页签时,保留用户横移落点,不拉回旧 tab。
        XCTAssertNil(
            TVTabFocusSelectionPolicy.restoredFocusAfterSuppression(
                active: .search,
                focused: .miniPlayer,
                suppressedActive: .search,
                suppressedFocused: .settings
            )
        )
        for destination in [TVRoot.Tab.sources, .playlists] {
            XCTAssertNil(
                TVTabFocusSelectionPolicy.restoredFocusAfterSuppression(
                    active: .search,
                    focused: .tab(destination),
                    suppressedActive: .search,
                    suppressedFocused: .settings
                ),
                "Leftward sweep onto \(destination.rawValue) must not be yanked back"
            )
        }
        // 弹层期间换了页(active 已变),仍收束掉顶栏旧焦点。
        XCTAssertEqual(
            TVTabFocusSelectionPolicy.restoredFocusAfterSuppression(
                active: .library,
                focused: .tab(.home),
                suppressedActive: .home,
                suppressedFocused: .tab(.home)
            ),
            .tab(.library)
        )
        // 弹层期间焦点未动且停在非当前 tab 时,仍回到当前 tab。
        XCTAssertEqual(
            TVTabFocusSelectionPolicy.restoredFocusAfterSuppression(
                active: .home,
                focused: .tab(.library),
                suppressedActive: .home,
                suppressedFocused: .tab(.library)
            ),
            .tab(.home)
        )
    }

    func testHomeBrowseMemoryPreservesRecommendationsAcrossTabSwitches() {
        let memory = TVHomeBrowseMemory()
        let song = Song(id: "rec-1", title: "Track", fileFormat: .mp3, filePath: "/a.mp3", sourceID: "s1")
        memory.cardID = "added:album-1"
        memory.recommendationCandidateKey = "1#0#true#true"
        memory.recommendationCandidates = [song]

        memory.forget()

        XCTAssertNil(memory.cardID)
        XCTAssertEqual(memory.recommendationCandidateKey, "1#0#true#true")
        XCTAssertEqual(memory.recommendationCandidates.map(\.id), ["rec-1"])
    }
}

#endif
