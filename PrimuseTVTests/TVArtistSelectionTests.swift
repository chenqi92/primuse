#if os(tvOS)
import PrimuseKit
import SwiftUI
import XCTest
@testable import PrimuseTV

@MainActor
final class TVArtistSelectionTests: XCTestCase {
    @MainActor private struct Fixture {
        let library: MusicLibrary
        let artist: Artist
        let store: TVStore
        let cleanup: () -> Void

        func draft(_ playlist: Playlist? = nil) -> ArtistSelectionDraft {
            ArtistSelectionDraft(artistID: artist.id, artistName: artist.name, playlist: playlist, library: library)
        }
    }

    private func fixture(count: Int = 3) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "src", name: "Music", type: .local))
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { true },
                                   catalogMirroring: .enabled(startDelay: .zero))
        func track(_ id: String, artist: String = "Mira", genre: String = "Pop") -> Song {
            Song(id: id, title: "Title \(id)", albumTitle: "\(artist) \(genre)", artistName: artist,
                 albumArtistName: artist, duration: 234, fileFormat: .mp3, filePath: "/\(id).mp3",
                 sourceID: "src", genre: genre)
        }
        var songs = (0..<count).map { track("track\($0)") }
        for id in ["outsider", "guest"] {
            var guest = track(id, artist: "Skye")
            guest.albumArtistName = "The Ensemble"
            songs.append(guest)
        }
        songs.append(track("chapter", genre: "Audiobook"))
        library.addSongs(songs, affectedSourceIDs: ["src"])
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let artist = try XCTUnwrap(library.visibleArtists.first { $0.name == "Mira" })
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        let catalog = store.caughtUpCatalog?.live
        return Fixture(library: library, artist: artist, store: store) {
            catalog?.close()
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testArtistScopeSearchesBeyondFirstPageAndArtworkCanComeFromElsewhere() async throws {
        let f = try await fixture(count: 5001)
        defer { f.cleanup() }
        let catalog = try XCTUnwrap(f.store.caughtUpCatalog?.live)
        let rows = try ArtistSelectionQuery(artistID: f.artist.id, search: "").fetchRows(catalog)
        XCTAssertEqual(rows.ids.count, 5001)
        let browser = LibraryListModel(query: ArtistSelectionQuery(artistID: f.artist.id, search: ""),
                                       reader: try XCTUnwrap(f.library.readableCatalogReader), revisions: nil,
                                       pageSize: 64, prefetchDistance: 64)
        await browser.reload()
        let last = await browser.waitForItem(at: 5000)
        XCTAssertEqual(last?.id, try catalog.songs(rowids: rows.ids.suffix(1)).first?.id)
        XCTAssertLessThanOrEqual(browser.materializedCount, 192)
        browser.deactivate()
        let matches = try ArtistSelectionQuery(artistID: f.artist.id, search: "track5000").fetchRows(catalog)
        XCTAssertEqual(try catalog.songs(rowids: matches.ids).map(\.id), ["track5000"])
        let covers = try ArtistSelectionQuery(artistID: nil, search: "outsider").fetchRows(catalog)
        XCTAssertEqual(try catalog.songs(rowids: covers.ids).map(\.id), ["outsider"])
        for invalid in ["outsider", "chapter", "missing"] {
            var draft = f.draft()
            draft.name = "Invalid"
            draft.toggle(invalid)
            do {
                try await f.library.saveArtistSelection(draft)
                XCTFail("Accepted \(invalid)")
            } catch {}
        }
        XCTAssertTrue(f.library.artistSelections(for: "Mira").isEmpty)
    }

    func testArtistCreditedOnlyOnAlbumCanSelectThatAlbumsSongs() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        let catalog = try XCTUnwrap(f.store.caughtUpCatalog?.live)
        let artistID = LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey("The Ensemble"))
        XCTAssertTrue(try catalog.artistSongRowList(artistID: artistID).isEmpty)
        let hits = await f.store.searchResults("theensemble")
        XCTAssertEqual(hits.artists.map(\.id), [artistID])
        XCTAssertEqual(hits.artists.first?.songCount, 2)
        let rows = try ArtistSelectionQuery(artistID: artistID, search: "").fetchRows(catalog)
        XCTAssertEqual(Set(try catalog.songs(rowids: rows.ids).map(\.id)), ["outsider", "guest"])
        var draft = ArtistSelectionDraft(artistID: artistID, artistName: "The Ensemble", playlist: nil, library: f.library)
        draft.name = "Live"
        draft.toggle("guest")
        try await f.library.saveArtistSelection(draft)
        XCTAssertEqual(f.library.artistSelections(for: "The Ensemble").map(\.name), ["Live"])
    }

    func testMultipleSelectionsKeepOrderAndIdentityAcrossRenameAndDelete() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        let library = f.library
        library.toggleLiked(songID: "track0")
        var draft = f.draft()
        draft.name = "  "
        draft.toggle("track1")
        XCTAssertFalse(draft.canSave)
        draft.name = "  Evening  "
        draft.toggle("track2")
        draft.toggle("track0")
        draft.toggle("track1")
        draft.move("track0", by: -1)
        XCTAssertTrue(library.artistSelections(for: "Mira").isEmpty)
        try await library.saveArtistSelection(draft)
        XCTAssertEqual(library.playlistMemberIDs(draft.id), ["track0", "track2"])
        let saved = try XCTUnwrap(library.artistSelections(for: "Mira").first)
        XCTAssertEqual(saved.name, "Evening")
        let cloud = PlaylistCloudSyncEnvelope(playlist: saved, songIdentities: [])
        let restored = try JSONDecoder().decode(PlaylistCloudSyncEnvelope.self, from: JSONEncoder().encode(cloud))
        XCTAssertEqual(restored.playlist.artistSelectionKey, draft.artistKey)
        let ordinary = Playlist(name: "Evening")
        XCTAssertNil(try JSONDecoder().decode(Playlist.self, from: JSONEncoder().encode(ordinary)).artistSelectionKey)
        var second = f.draft()
        second.name = "Morning"
        second.toggle("track1")
        try await library.saveArtistSelection(second)
        XCTAssertEqual(library.artistSelections(for: "Mira").count, 2)
        XCTAssertTrue(library.artistSelections(for: "Skye").isEmpty)

        var edit = f.draft(saved)
        edit.move("track0", by: 1)
        try await library.saveArtistSelection(edit)
        XCTAssertEqual(library.playlistMemberIDs(saved.id), ["track2", "track0"])
        XCTAssertTrue(library.renamePlaylist(id: saved.id, to: "Night"))
        edit.name = "Stale"
        do {
            try await library.saveArtistSelection(edit)
            XCTFail("An old editor overwrote a newer playlist")
        } catch {}
        library.deletePlaylist(id: second.id)
        XCTAssertEqual(library.artistSelections(for: "Mira").map(\.name), ["Night"])
        XCTAssertTrue(library.isLiked(songID: "track0"))
        XCTAssertFalse(library.isLiked(songID: "track2"))
    }

    private func cover() throws -> ArtistSelectionDraft.Cover {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).pngData { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        return .image(try XCTUnwrap(LibraryArtworkImageProcessor.processUpload(image)))
    }

    func testCustomImageStaysWithPlaylistAndCanReturnToAutomatic() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        var draft = f.draft()
        draft.name = "Mix"
        draft.toggle("track0")
        draft.cover = try cover()
        let owner = LibraryArtworkOwner(kind: .playlist, id: draft.id)
        XCTAssertNil(f.library.artworkPresentation(for: owner).uploadedContentID)
        try await f.library.saveArtistSelection(draft)
        let contentID = try XCTUnwrap(f.library.artworkPresentation(for: owner).uploadedContentID)
        var edit = f.draft(try XCTUnwrap(f.library.artistSelections(for: "Mira").first))
        edit.toggle("track0")
        edit.toggle("track1")
        try await f.library.saveArtistSelection(edit)
        XCTAssertEqual(f.library.artworkPresentation(for: owner).uploadedContentID, contentID)
        var reset = f.draft(try XCTUnwrap(f.library.artistSelections(for: "Mira").first))
        reset.cover = .automatic
        try await f.library.saveArtistSelection(reset)
        XCTAssertNil(f.library.artworkPresentation(for: owner).uploadedContentID)
    }

    func testRemoteCanFocusEditorAndSavedSelections() async throws {
        let f = try await fixture(count: 20)
        defer { f.cleanup() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        func render(_ name: String, _ page: some View) async throws {
            let host = UIHostingController(rootView: page.environment(f.store).environment(TVThemeState.shared)
                .environment(TVAppearanceState()).preferredColorScheme(.dark))
            window.rootViewController = host
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(650))
            host.view.layoutIfNeeded()
            let focusSystem = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
            XCTAssertNotNil(focusSystem.focusedItem, name)
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let screenshot = XCTAttachment(image: image)
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        let artist = TVArtist(id: f.artist.id, name: f.artist.name, tint: .cyan, tint2: .blue, glyph: "M", songCount: 20)
        try await render("artist-selection-entry", TVArtistDetailView(artist: artist).environment(MusicIntelligenceService()))
        let page = ArtistSelectionsView(artistID: f.artist.id, artistName: f.artist.name, library: f.library) { _ in false }
        try await render("artist-selection-editor", page)
        var draft = f.draft()
        draft.name = "Acoustic sessions"
        draft.cover = try cover()
        draft.toggle("track2")
        draft.toggle("track0")
        try await f.library.saveArtistSelection(draft)
        try await render("artist-selection-overview", page)
        try await render("artist-selection-covers", ArtistSelectionCoverPicker(library: f.library) { _ in })
    }

    func testFocusedTitleFieldSurvivesCancelRemoteExitDiscardSaveAndNextDraft() async throws {
        let f = try await fixture(count: 4)
        defer { f.cleanup() }
        var seed = f.draft()
        seed.name = "Original"
        seed.toggle("track0")
        try await f.library.saveArtistSelection(seed)

        typealias AXSetter = @convention(c) (Bool) -> Void
        var axSetters: [AXSetter] = []
        if let lib = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW) {
            for symbol in ["_AXSSetAutomationEnabled", "_AXSApplicationAccessibilitySetEnabled"] {
                if let ptr = dlsym(lib, symbol) { axSetters.append(unsafeBitCast(ptr, to: AXSetter.self)) }
            }
            axSetters.forEach { $0(true) }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let page = ArtistSelectionsView(artistID: f.artist.id, artistName: f.artist.name, library: f.library) { _ in false }
            .environment(f.store)
            .environment(TVThemeState.shared)
            .environment(TVAppearanceState())
            .preferredColorScheme(.dark)
        let host = UIHostingController(rootView: page)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            axSetters.forEach { $0(false) }
        }

        func waitUntil(_ description: String, timeout: Duration = .seconds(5),
                       failureDetail: () -> String = { "" }, condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    let extra = failureDetail()
                    XCTFail("Timed out waiting for \(description)\(extra.isEmpty ? "" : " (\(extra))")")
                    return
                }
                try await Task.sleep(for: .milliseconds(35))
            }
        }
        func firstAX(in root: NSObject, matching match: (NSObject) -> Bool) -> NSObject? {
            var visited = Set<ObjectIdentifier>()
            func visit(_ node: NSObject) -> NSObject? {
                guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
                if match(node) { return node }
                let count = node.accessibilityElementCount()
                if (1..<2_000).contains(count) {
                    for i in 0..<count {
                        if let child = node.accessibilityElement(at: i) as? NSObject, let hit = visit(child) { return hit }
                    }
                }
                if let view = node as? UIView {
                    for sub in view.subviews where !sub.isHidden {
                        if let hit = visit(sub) { return hit }
                    }
                }
                return nil
            }
            return visit(root)
        }
        func allViews<T: UIView>(of type: T.Type, in root: UIView) -> [T] {
            var found: [T] = []
            if let cast = root as? T, !cast.isHidden { found.append(cast) }
            for sub in root.subviews where !sub.isHidden { found.append(contentsOf: allViews(of: type, in: sub)) }
            return found
        }
        func tap(_ action: String) async throws {
            var element: NSObject?
            try await waitUntil("button \(action)") {
                window.layoutIfNeeded()
                guard host.presentedViewController?.transitionCoordinator == nil else { return false }
                element = firstAX(in: window) {
                    $0.responds(to: NSSelectorFromString("accessibilityIdentifier")) &&
                        $0.value(forKey: "accessibilityIdentifier") as? String == "artist.selection.\(action)" &&
                        !$0.accessibilityTraits.contains(.notEnabled)
                }
                return element != nil
            }
            XCTAssertTrue(try XCTUnwrap(element, action).accessibilityActivate(), action)
        }
        func focusItemRect(_ item: UIFocusItem) -> CGRect? {
            if let view = item as? UIView {
                return view.convert(view.bounds, to: window)
            }
            if let space = item.focusItemContainer?.coordinateSpace {
                return space.convert(item.frame, to: window.coordinateSpace)
            }
            var parent = item.parentFocusEnvironment
            while let current = parent {
                if let hostView = current as? UIView {
                    return hostView.convert(item.frame, to: window)
                }
                if let space = current.focusItemContainer?.coordinateSpace {
                    return space.convert(item.frame, to: window.coordinateSpace)
                }
                parent = current.parentFocusEnvironment
            }
            return item.frame.isEmpty ? nil : item.frame
        }
        func activeAlert() -> UIAlertController? {
            if let direct = host.presentedViewController as? UIAlertController,
               direct.transitionCoordinator == nil {
                return direct
            }
            if let nested = host.presentedViewController?.presentedViewController as? UIAlertController,
               nested.transitionCoordinator == nil {
                return nested
            }
            return nil
        }
        func focusedTitleField(expecting expected: String) async throws -> UITextField {
            let focusSystem = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
            var matched: UITextField?
            try await waitUntil("focused title field '\(expected)'", failureDetail: {
                let itemDesc = focusSystem.focusedItem.map {
                    "\(type(of: $0)) rect=\(focusItemRect($0) ?? .zero)"
                } ?? "nil"
                let fieldDesc = matched.map {
                    "rect=\($0.convert($0.bounds, to: window)) canFocus=\($0.canBecomeFocused) canFirst=\($0.canBecomeFirstResponder) isFirst=\($0.isFirstResponder)"
                } ?? "nil"
                return "focusedItem=\(itemDesc), field=\(fieldDesc)"
            }) {
                host.view.layoutIfNeeded()
                window.layoutIfNeeded()
                focusSystem.updateFocusIfNeeded()
                matched = allViews(of: UITextField.self, in: host.view).first { ($0.text ?? "") == expected }
                guard let field = matched else { return false }
                let fieldRect = field.convert(field.bounds, to: window)
                guard !fieldRect.isEmpty else { return false }
                let isFocusedOnField = { () -> Bool in
                    if field.isFirstResponder { return true }
                    guard let item = focusSystem.focusedItem else { return false }
                    if let view = item as? UIView,
                       view === field || field.isDescendant(of: view) || view.isDescendant(of: field) {
                        return true
                    }
                    guard let rect = focusItemRect(item), !rect.isEmpty, rect.height < 300 else { return false }
                    return rect.insetBy(dx: -12, dy: -12).intersects(fieldRect)
                }
                if isFocusedOnField() { return true }
                focusSystem.requestFocusUpdate(to: field)
                focusSystem.updateFocusIfNeeded()
                if !field.isFirstResponder, field.canBecomeFirstResponder {
                    _ = field.becomeFirstResponder()
                }
                return isFocusedOnField()
            }
            return try XCTUnwrap(matched)
        }
        func sendRemoteExitMenuPress() async {
            let menuCode = NSNumber(value: UIPress.PressType.menu.rawValue)
            func menuRecognizers(in view: UIView) -> [UIGestureRecognizer] {
                let own = (view.gestureRecognizers ?? []).filter {
                    $0.isEnabled && (
                        $0.allowedPressTypes.contains(menuCode) ||
                            NSStringFromClass(type(of: $0)).contains("UIKitGestureRecognizer")
                    )
                }
                return own + view.subviews.flatMap(menuRecognizers(in:))
            }
            let recognizers = menuRecognizers(in: window)
            let responder = (UIFocusSystem.focusSystem(for: window)?.focusedItem as? UIResponder)
                ?? recognizers.last?.view
                ?? host.view!
            let now = ProcessInfo.processInfo.systemUptime
            let press = MenuExitTestPress(
                window: window,
                responder: responder,
                recognizers: recognizers,
                timestamp: now
            )
            let began = MenuExitTestPressesEvent(press: press, timestamp: now)
            for gesture in recognizers {
                gesture.pressesBegan([press], with: began)
            }
            press.finish(at: now + 0.02)
            let ended = MenuExitTestPressesEvent(press: press, timestamp: now + 0.02)
            for gesture in recognizers {
                gesture.pressesEnded([press], with: ended)
            }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(40))
            window.layoutIfNeeded()
            if !allViews(of: UITextField.self, in: host.view).isEmpty && host.presentedViewController == nil {
                let fallbackNow = ProcessInfo.processInfo.systemUptime
                let fallbackPress = MenuExitTestPress(
                    window: window,
                    responder: responder,
                    recognizers: [],
                    timestamp: fallbackNow
                )
                responder.pressesBegan([fallbackPress], with: MenuExitTestPressesEvent(press: fallbackPress, timestamp: fallbackNow))
                fallbackPress.finish(at: fallbackNow + 0.02)
                responder.pressesEnded([fallbackPress], with: MenuExitTestPressesEvent(press: fallbackPress, timestamp: fallbackNow + 0.02))
            }
        }

        // 1. 打开编辑器，输入框持有焦点时按取消按钮直接退出回概览。
        try await tap("edit")
        _ = try await focusedTitleField(expecting: "Original")
        try await tap("cancel")
        try await waitUntil("cancel returned to overview") {
            allViews(of: UITextField.self, in: host.view).isEmpty
        }

        // 2. 再次打开，输入框仍有焦点时按遥控器 Menu/返回（onExitCommand）直接退出。
        try await tap("edit")
        _ = try await focusedTitleField(expecting: "Original")
        await sendRemoteExitMenuPress()
        try await waitUntil("remote exit returned to overview") {
            allViews(of: UITextField.self, in: host.view).isEmpty
        }

        // 3. 修改标题后收起系统键盘并按遥控器返回，触发放弃修改弹窗并确认放弃。
        try await tap("edit")
        let unsavedField = try await focusedTitleField(expecting: "Original")
        unsavedField.text = "Unsaved Draft"
        unsavedField.sendActions(for: .editingChanged)
        _ = unsavedField.resignFirstResponder()
        if host.presentedViewController != nil, activeAlert() == nil {
            host.dismiss(animated: false)
        }
        try await waitUntil("keyboard dismissed before remote exit") {
            host.presentedViewController == nil
        }
        await sendRemoteExitMenuPress()
        try await waitUntil("discard dialog presented") {
            activeAlert() != nil
        }
        let alert = try XCTUnwrap(activeAlert())
        let discard = try XCTUnwrap(alert.actions.first { $0.style == .destructive })
        let handler = try XCTUnwrap(discard.value(forKey: "handler") as AnyObject?)
        (alert.presentingViewController ?? host).dismiss(animated: false)
        typealias AlertActionBlock = @convention(block) (UIAlertAction) -> Void
        unsafeBitCast(handler, to: AlertActionBlock.self)(discard)

        // 4. 重新打开确认仍是旧值，修改后保存并立即退出回概览。
        try await tap("edit")
        let saveField = try await focusedTitleField(expecting: "Original")
        saveField.text = "Saved Selection"
        saveField.sendActions(for: .editingChanged)
        try await tap("save")
        try await waitUntil("saved selection persisted") {
            f.library.artistSelections(for: f.artist.name).map(\.name) == ["Saved Selection"]
        }

        // 5. 紧接着新建另一份草稿，验证新草稿输入框为空、重新获得焦点且可再次无崩溃退出。
        try await tap("new")
        _ = try await focusedTitleField(expecting: "")
        try await tap("cancel")
        try await waitUntil("returned to overview") {
            allViews(of: UITextField.self, in: host.view).isEmpty
        }
        XCTAssertEqual(f.library.artistSelections(for: f.artist.name).map(\.name), ["Saved Selection"])
    }
}

private final class MenuExitTestPress: UIPress {
    private weak var targetWindow: UIWindow?
    private weak var targetResponder: UIResponder?
    private let attachedRecognizers: [UIGestureRecognizer]
    private var currentPhase: UIPress.Phase = .began
    private var currentTimestamp: TimeInterval

    init(window: UIWindow, responder: UIResponder, recognizers: [UIGestureRecognizer], timestamp: TimeInterval) {
        self.targetWindow = window
        self.targetResponder = responder
        self.attachedRecognizers = recognizers
        self.currentTimestamp = timestamp
        super.init()
    }

    override var type: UIPress.PressType { .menu }
    override var phase: UIPress.Phase { currentPhase }
    override var timestamp: TimeInterval { currentTimestamp }
    override var force: CGFloat { currentPhase == .ended ? 0 : 1 }
    override var window: UIWindow? { targetWindow }
    override var responder: UIResponder? { targetResponder }
    override var gestureRecognizers: [UIGestureRecognizer]? { attachedRecognizers }

    func finish(at time: TimeInterval) {
        currentPhase = .ended
        currentTimestamp = time
    }
}

private final class MenuExitTestPressesEvent: UIPressesEvent {
    private let singlePress: UIPress
    private let eventTimestamp: TimeInterval

    init(press: UIPress, timestamp: TimeInterval) {
        self.singlePress = press
        self.eventTimestamp = timestamp
        super.init()
    }

    override var type: UIEvent.EventType { .presses }
    override var timestamp: TimeInterval { eventTimestamp }
    override var allPresses: Set<UIPress> { [singlePress] }
    override func presses(for gesture: UIGestureRecognizer) -> Set<UIPress> {
        singlePress.gestureRecognizers?.contains(where: { $0 === gesture }) == true ? [singlePress] : []
    }
}
#endif
