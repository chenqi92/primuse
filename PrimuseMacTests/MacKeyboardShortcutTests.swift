import AppKit
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacKeyboardShortcutTests: XCTestCase {
    func testRecorderCapturesCommandKeyEquivalentsOnlyWhileRecording() throws {
        let recorder = MacShortcutRecorderNSView()
        var captured: [MacKeyboardShortcut] = []
        recorder.onKeyDown = { event in
            captured.append(MacKeyboardShortcut.appKitShortcut(from: event))
        }

        let cmdRight = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{F703}",
            charactersIgnoringModifiers: "\u{F703}",
            isARepeat: false,
            keyCode: 124
        ))

        XCTAssertFalse(recorder.performKeyEquivalent(with: cmdRight))
        XCTAssertTrue(captured.isEmpty)

        recorder.isRecording = true
        XCTAssertTrue(recorder.performKeyEquivalent(with: cmdRight))
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured.first?.keyCode, 124)
        XCTAssertEqual(captured.first?.modifiers, MacKeyboardShortcut.commandModifier)

        let repeatedCmdH = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "H",
            charactersIgnoringModifiers: "h",
            isARepeat: true,
            keyCode: 4
        ))
        XCTAssertTrue(recorder.performKeyEquivalent(with: repeatedCmdH))
        XCTAssertEqual(captured.count, 1)

        recorder.isRecording = false
    }

    func testRecorderCancelsWhenHostWindowResignsKeyOrAppResignsActive() {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let otherWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let recorder = MacShortcutRecorderNSView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        hostWindow.contentView?.addSubview(recorder)

        var cancelCount = 0
        recorder.onCancelRecording = {
            cancelCount += 1
        }
        recorder.isRecording = true

        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: otherWindow)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(cancelCount, 0)

        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: hostWindow)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(cancelCount, 1)

        recorder.isRecording = true
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(cancelCount, 2)
    }

    func testStoreMenuShortcutsReflectCustomizationAndSuspendDuringRecordingOrTextEditing() {
        let suiteName = "primuse.tests.macShortcuts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacKeyboardShortcutStore(
            defaults: defaults,
            observesWindowContext: false
        )

        // Bare Space is handled by the key monitor and never exposed as an NSMenuItem equivalent.
        XCTAssertNil(store.menuKeyboardShortcut(for: .playPause))
        // Modifier-bearing defaults sync into the macOS menu bar.
        XCTAssertEqual(
            store.menuKeyboardShortcut(for: .nextTrack),
            KeyboardShortcut(.rightArrow, modifiers: .command)
        )
        XCTAssertEqual(
            store.menuKeyboardShortcut(for: .toggleLike),
            KeyboardShortcut(KeyEquivalent("h"), modifiers: [.command, .shift])
        )

        // Assigning a custom shortcut updates local persistence and menu bar projection.
        let customPlayPause = MacKeyboardShortcut(
            keyCode: 35,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.optionModifier,
            keyEquivalent: "p"
        )
        store.assign(customPlayPause, to: .playPause)
        XCTAssertEqual(
            store.menuKeyboardShortcut(for: .playPause),
            KeyboardShortcut(KeyEquivalent("p"), modifiers: [.command, .option])
        )

        // Menu equivalents suspend while recording, editing text, or on ineligible windows.
        store.recordingAction = .nextTrack
        XCTAssertNil(store.menuKeyboardShortcut(for: .nextTrack))
        store.recordingAction = nil
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .nextTrack))

        store.isEditingText = true
        XCTAssertNil(store.menuKeyboardShortcut(for: .nextTrack))
        store.isEditingText = false
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .nextTrack))

        store.isEligibleWindow = false
        XCTAssertNil(store.menuKeyboardShortcut(for: .nextTrack))
        store.isEligibleWindow = true
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .nextTrack))

        // Reloading from local UserDefaults picks up updated local bindings.
        let localStore = MacKeyboardShortcutStore(
            defaults: defaults,
            observesWindowContext: false
        )
        XCTAssertEqual(localStore.shortcut(for: .playPause), customPlayPause)
        localStore.remove(.toggleMute)
        store.reloadFromDefaults()
        XCTAssertNil(store.shortcut(for: .toggleMute))
    }

    func testStoreSuspendsMenuShortcutsOnFieldEditorFocusAndResumesOnBlur() {
        let suiteName = "primuse.tests.macShortcutsFocus.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let window = StubMainWindow()
        let textField = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        textField.isEditable = true
        window.contentView?.addSubview(textField)

        let store = MacKeyboardShortcutStore(
            defaults: defaults,
            observesWindowContext: false,
            acceptsWindow: PrimuseAppDelegate.acceptsKeyboardShortcut(in:)
        )
        store.observeKeyWindow(window)

        XCTAssertTrue(store.isEligibleWindow)
        XCTAssertFalse(store.isEditingText)
        XCTAssertFalse(store.suspendsMenuKeyEquivalents)
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .previousTrack))
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .volumeUp))
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .focusSearch))
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .editCurrentSongTags))
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .navigateBack))

        // Focusing the field activates the window's field editor before any typing occurs.
        XCTAssertTrue(window.makeFirstResponder(textField))
        XCTAssertTrue(window.firstResponder is NSTextView)
        XCTAssertTrue(store.isEditingText)
        XCTAssertTrue(store.suspendsMenuKeyEquivalents)
        XCTAssertNil(store.menuKeyboardShortcut(for: .previousTrack))
        XCTAssertNil(store.menuKeyboardShortcut(for: .volumeUp))
        XCTAssertNil(store.menuKeyboardShortcut(for: .volumeDown))
        XCTAssertNil(store.menuKeyboardShortcut(for: .focusSearch))
        XCTAssertNil(store.menuKeyboardShortcut(for: .editCurrentSongTags))
        XCTAssertNil(store.menuKeyboardShortcut(for: .navigateBack))

        // Leaving the text field immediately clears editing state and restores menu bindings.
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(store.isEditingText)
        XCTAssertFalse(store.suspendsMenuKeyEquivalents)
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .previousTrack))
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .navigateBack))
    }

    func testStoreSuspendsMenuShortcutsInSettingsWindowSheetsAndPanels() {
        let suiteName = "primuse.tests.macShortcutsWindow.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacKeyboardShortcutStore(
            defaults: defaults,
            observesWindowContext: false,
            acceptsWindow: PrimuseAppDelegate.acceptsKeyboardShortcut(in:)
        )

        let mainWindow = StubMainWindow()
        store.observeKeyWindow(mainWindow)
        XCTAssertTrue(store.isEligibleWindow)
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .previousTrack))

        let settingsWindow = StubMainWindow()
        settingsWindow.setFrameAutosaveName("PrimuseSettings")
        store.observeKeyWindow(settingsWindow)
        XCTAssertFalse(store.isEligibleWindow)
        XCTAssertTrue(store.suspendsMenuKeyEquivalents)
        XCTAssertNil(store.menuKeyboardShortcut(for: .previousTrack))

        let miniPlayerWindow = StubMainWindow()
        miniPlayerWindow.setFrameAutosaveName("PrimuseMiniPlayer")
        store.observeKeyWindow(miniPlayerWindow)
        XCTAssertTrue(store.isEligibleWindow)
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .previousTrack))

        let sheetWindow = StubSheetWindow(parentWindow: mainWindow)
        store.observeKeyWindow(sheetWindow)
        XCTAssertFalse(store.isEligibleWindow)
        XCTAssertNil(store.menuKeyboardShortcut(for: .focusSearch))

        let hostWithSheet = StubWindowWithAttachedSheet(sheet: sheetWindow)
        store.observeKeyWindow(hostWithSheet)
        XCTAssertFalse(store.isEligibleWindow)
        XCTAssertNil(store.menuKeyboardShortcut(for: .navigateBack))

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        store.observeKeyWindow(panel)
        XCTAssertFalse(store.isEligibleWindow)
        XCTAssertNil(store.menuKeyboardShortcut(for: .editCurrentSongTags))
    }

    func testLyricsEditorShortcutGatesBlockTranscriptionAndSyllableFocus() {
        XCTAssertFalse(LyricsEditorView.hasModalSubpanelForShortcuts())
        XCTAssertTrue(LyricsEditorView.hasModalSubpanelForShortcuts(isTranscribingAudio: true))
        XCTAssertTrue(LyricsEditorView.hasModalSubpanelForShortcuts(versionBusy: true))
        XCTAssertFalse(LyricsEditorView.isTextInputFocusedForShortcuts())
        XCTAssertTrue(LyricsEditorView.isTextInputFocusedForShortcuts(hasFocusedSyllable: true))
    }

    func testSongTableSpaceActivatesFocusedRowOutsideMultiSelection() throws {
        let dataSource = StubSongTableDataSource(rowCount: 3)
        let tableView = MacSongNativeTableNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        tableView.dataSource = dataSource
        tableView.reloadData()
        tableView.focusedRow = 1

        var activations: [(row: Int, isSpace: Bool)] = []
        tableView.onKeyActivateRow = { row, isSpace in
            activations.append((row, isSpace))
        }
        tableView.isSelectionActive = { false }

        let space = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: 49
        ))

        tableView.keyDown(with: space)
        XCTAssertEqual(activations.count, 1)
        XCTAssertEqual(activations.first?.row, 1)
        XCTAssertEqual(activations.first?.isSpace, true)

        tableView.isSelectionActive = { true }
        tableView.keyDown(with: space)
        XCTAssertEqual(activations.count, 2)
        XCTAssertEqual(activations.last?.row, 1)
        XCTAssertEqual(activations.last?.isSpace, true)
    }

    func testRouteSwitchTracksBackAndForwardHistory() {
        let routeSwitch = MacRouteSwitch()
        XCTAssertFalse(routeSwitch.canGoBack)
        XCTAssertFalse(routeSwitch.canGoForward)

        routeSwitch.recordTransition(from: .home, to: .section(.songs))
        routeSwitch.recordTransition(from: .section(.songs), to: .section(.albums))
        routeSwitch.recordTransition(from: .section(.albums), to: .section(.albums))

        XCTAssertTrue(routeSwitch.canGoBack)
        XCTAssertFalse(routeSwitch.canGoForward)

        XCTAssertEqual(routeSwitch.popBack(current: .section(.albums)), .section(.songs))
        XCTAssertTrue(routeSwitch.canGoForward)
        XCTAssertEqual(routeSwitch.popBack(current: .section(.songs)), .home)
        XCTAssertFalse(routeSwitch.canGoBack)

        XCTAssertEqual(routeSwitch.popForward(current: .home), .section(.songs))
        // Navigating to a fresh route clears forward history.
        routeSwitch.recordTransition(from: .section(.songs), to: .search)
        XCTAssertFalse(routeSwitch.canGoForward)
        XCTAssertEqual(routeSwitch.popBack(current: .search), .section(.songs))
    }

    func testRouteSwitchPopsDetailStackBeforeSidebarHistory() {
        let routeSwitch = MacRouteSwitch()
        routeSwitch.recordTransition(from: .home, to: .section(.albums))

        var pathDepth = 0
        var events: [String] = []
        let initialNavID = routeSwitch.navigationID
        routeSwitch.setDetailPathHandler(
            navigationID: initialNavID,
            depth: { pathDepth },
            pop: {
                guard pathDepth > 0 else { return false }
                pathDepth -= 1
                events.append("pathPop")
                return true
            }
        )

        let inlineID = UUID()
        routeSwitch.registerDetailBackHandler(id: inlineID) {
            events.append("inlineAlbum")
            routeSwitch.unregisterDetailBackHandler(id: inlineID)
        }

        pathDepth = 1
        let pushedID = UUID()
        routeSwitch.registerDetailBackHandler(id: pushedID) {
            pathDepth -= 1
            events.append("pushedArtist")
            routeSwitch.unregisterDetailBackHandler(id: pushedID)
        }

        let subDetailID = UUID()
        routeSwitch.registerDetailBackHandler(id: subDetailID) {
            events.append("artistAllSongs")
            routeSwitch.unregisterDetailBackHandler(id: subDetailID)
        }

        XCTAssertTrue(routeSwitch.popDetailIfPossible())
        XCTAssertEqual(events, ["artistAllSongs"])
        XCTAssertEqual(routeSwitch.navigationID, initialNavID)

        XCTAssertTrue(routeSwitch.popDetailIfPossible())
        XCTAssertEqual(events, ["artistAllSongs", "pushedArtist"])
        XCTAssertEqual(pathDepth, 0)

        XCTAssertTrue(routeSwitch.popDetailIfPossible())
        XCTAssertEqual(events, ["artistAllSongs", "pushedArtist", "inlineAlbum"])

        // Once detail stack is empty, sidebar back history handles the next back action.
        XCTAssertFalse(routeSwitch.popDetailIfPossible())
        XCTAssertEqual(routeSwitch.popBack(current: .section(.albums)), .home)

        // When a pushed path exists without a back button at that depth, path pops before inline detail.
        let lowerInlineID = UUID()
        routeSwitch.registerDetailBackHandler(id: lowerInlineID) {
            events.append("lowerInline")
            routeSwitch.unregisterDetailBackHandler(id: lowerInlineID)
        }
        pathDepth = 1
        XCTAssertTrue(routeSwitch.popDetailIfPossible())
        XCTAssertEqual(events.last, "pathPop")
        XCTAssertEqual(pathDepth, 0)

        // Switching sidebar routes clears stale detail handlers from the previous navigationID.
        routeSwitch.resetDetailNavigation()
        XCTAssertFalse(routeSwitch.canPopDetail)
        XCTAssertFalse(routeSwitch.popDetailIfPossible())
    }

    func testRouteSwitchCanPopDetailAndMainWindowNavigationNowPlayingPriority() {
        let routeSwitch = MacRouteSwitch()
        XCTAssertFalse(routeSwitch.canPopDetail)

        var pathDepth = 0
        routeSwitch.setDetailPathHandler(
            navigationID: routeSwitch.navigationID,
            depth: { pathDepth },
            pop: {
                guard pathDepth > 0 else { return false }
                pathDepth -= 1
                return true
            }
        )
        XCTAssertFalse(routeSwitch.canPopDetail)

        pathDepth = 1
        XCTAssertTrue(routeSwitch.canPopDetail)
        routeSwitch.isSwitching = true
        XCTAssertFalse(routeSwitch.canPopDetail)
        routeSwitch.isSwitching = false
        XCTAssertTrue(routeSwitch.canPopDetail)

        routeSwitch.recordTransition(from: .home, to: .section(.songs))
        routeSwitch.requested = .section(.songs)
        routeSwitch.shown = .section(.songs)

        var closedNowPlaying = 0
        var navigatedRoutes: [MacRoute] = []

        let windowedNowPlaying = MacMainWindowNavigation.OverlayState(
            isNowPlayingPresented: true,
            isWindowFullScreen: false,
            showsFullscreenEffectPicker: false
        )
        XCTAssertTrue(MacMainWindowNavigation.canGoBack(routeSwitch: routeSwitch, overlay: windowedNowPlaying))
        XCTAssertFalse(MacMainWindowNavigation.canGoForward(routeSwitch: routeSwitch, overlay: windowedNowPlaying))
        XCTAssertTrue(MacMainWindowNavigation.performBack(
            routeSwitch: routeSwitch,
            overlay: windowedNowPlaying,
            closeNowPlaying: { closedNowPlaying += 1 },
            navigateToRoute: { navigatedRoutes.append($0) }
        ))
        XCTAssertEqual(closedNowPlaying, 1)
        XCTAssertEqual(pathDepth, 1)
        XCTAssertTrue(navigatedRoutes.isEmpty)

        let fullScreenNowPlaying = MacMainWindowNavigation.OverlayState(
            isNowPlayingPresented: true,
            isWindowFullScreen: true,
            showsFullscreenEffectPicker: false
        )
        XCTAssertFalse(MacMainWindowNavigation.canGoBack(routeSwitch: routeSwitch, overlay: fullScreenNowPlaying))
        XCTAssertFalse(MacMainWindowNavigation.performBack(
            routeSwitch: routeSwitch,
            overlay: fullScreenNowPlaying,
            closeNowPlaying: { closedNowPlaying += 1 },
            navigateToRoute: { navigatedRoutes.append($0) }
        ))
        XCTAssertEqual(closedNowPlaying, 1)
        XCTAssertEqual(pathDepth, 1)
    }

    private func openWindow<Page: View>(_ page: Page) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: page)
        window.orderFront(nil)
        return window
    }

    private func closeWindow(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    private func waitUntil(
        _ step: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), step, file: file, line: line)
    }

    /// 页面自己画的返回键也算一层：⌘[ 退的是它，走的是最新那份动作；侧栏再点当前那一项靠它知道还没到最上面（#658）。
    func testPageDrawnBackButtonsTakePartInGoingBack() async throws {
        let routeSwitch = MacRouteSwitch()
        let probe = PageDrawnBackProbe()
        let window = openWindow(PageDrawnBackPage(probe: probe).environment(\.macDetailBackRouter, routeSwitch))
        defer { closeWindow(window) }

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(routeSwitch.canPopDetail, "the section's own page has nothing to go back to")
        probe.folders = ["Harbour"]
        try await waitUntil("an open folder counts") { routeSwitch.canPopDetail }
        probe.folders = ["Harbour", "Pier Nine"]
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(routeSwitch.popDetailIfPossible())
        XCTAssertEqual(probe.folders, ["Harbour"], "one level up, not all the way")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(routeSwitch.popDetailIfPossible())
        XCTAssertEqual(probe.folders, [])
        try await waitUntil("back at the section's own page") { !routeSwitch.canPopDetail }

        // 真的目录页上那个返回键也登记了。
        window.contentView = NSHostingView(rootView: HomeFolderBrowser(showsInlineBack: true)
            .environment(HomeDiscoveryModel())
            .applyPrimuseEnvironments()
            .environment(\.macDetailBackRouter, routeSwitch))
        try await waitUntil("the folder page counts") { routeSwitch.canPopDetail }
        window.contentView = nil
        try await waitUntil("the folder page is gone") { !routeSwitch.canPopDetail }
    }

    /// 页面换了样子（读着、读好了、读不出来），登记的还是那一份：新的样子先出现、旧的才离开，不能跟着旧的一起撤了。
    /// 到了这一栏的最上面就没有可退的，再往里点又有了。
    func testGoingBackStaysRegisteredWhileThePageChangesShape() async throws {
        let routeSwitch = MacRouteSwitch()
        let probe = PageDrawnBackProbe()
        probe.folders = ["Harbour"]
        let window = openWindow(PageLevelBackPage(probe: probe).environment(\.macDetailBackRouter, routeSwitch))
        defer { closeWindow(window) }
        try await waitUntil("an open folder counts") { routeSwitch.canPopDetail }
        for isLoaded in [true, false, true] {
            probe.isLoaded = isLoaded
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(routeSwitch.canPopDetail, "loaded: \(isLoaded)")
        }
        XCTAssertTrue(routeSwitch.popDetailIfPossible())
        XCTAssertEqual(probe.folders, [])
        try await waitUntil("nothing left to go back to") { !routeSwitch.canPopDetail }
        probe.folders = ["Orchard"]
        try await waitUntil("another folder counts again") { routeSwitch.canPopDetail }
    }

    /// 一档本地节目往下滚，返回键那一行滚走就没了，这一页照样退得回去，侧栏点「播客」也有反应。
    func testAScrolledPodcastShowCanStillBeLeft() async throws {
        let songs = (1...150).map { (number: Int) in
            Song(id: "harbour-talks-\(number)", title: "Talk \(number)", albumTitle: "Harbour Talks", artistName: "Mira Holt",
                 trackNumber: number, duration: 900, fileFormat: .mp3,
                 filePath: "/shows/Harbour Talks/\(number).mp3", sourceID: "attic-shelf", genre: "Podcast")
        }
        let show = try XCTUnwrap(SpokenWordBookGrouping.books(from: songs.map { song in
            SpokenWordBookItem(id: song.id, title: song.title, albumTitle: song.albumTitle, artist: song.artistName,
                               trackNumber: song.trackNumber, duration: song.duration, fileName: song.filePath, sourceID: song.sourceID)
        }).first)
        let routeSwitch = MacRouteSwitch()
        var left = 0
        let window = openWindow(
            LocalPodcastShowDetailView(entry: .init(book: show, songs: songs), onMacInlineBack: { left += 1 })
                .applyPrimuseEnvironments()
                .environment(\.macDetailBackRouter, routeSwitch)
        )
        defer { closeWindow(window) }
        try await waitUntil("the show counts") { routeSwitch.canPopDetail }
        try await scrollToTheEnd(of: window)
        XCTAssertTrue(routeSwitch.canPopDetail, "the row with the back button has scrolled away")
        XCTAssertTrue(routeSwitch.popDetailIfPossible())
        XCTAssertEqual(left, 1)
    }

    /// 歌曲页按文件夹列着：打开的文件夹往下滚也一样；一层层退到最上面就不算了。
    func testAScrolledFolderOnTheSongsPageCanStillBeLeft() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SongsFolderBack-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: folder.appendingPathComponent("library")))
        await library.whenReady()
        let sources = SourcesStore(storageDirectoryURL: folder.appendingPathComponent("sources"))
        sources.add(MusicSource(id: "attic-shelf", name: "Attic Shelf", type: .webdav,
                                extraConfig: MusicSource.encodeScannedDirectories(["/music"], into: nil, type: .webdav)))
        await library.addSongsAndWaitForCatalog((1...150).map { (number: Int) in
            Song(id: "low-tide-\(number)", title: "Take \(number)", albumTitle: "Low Tide", artistName: "Mira Holt",
                 trackNumber: number, duration: 180, fileFormat: .flac,
                 filePath: "/music/Harbour/\(number).flac", sourceID: "attic-shelf")
        })
        let browseKey = LibrarySongBrowseModePreference.storageKey
        let previousBrowse = UserDefaults.standard.object(forKey: browseKey)
        defer { UserDefaults.standard.set(previousBrowse, forKey: browseKey) }
        UserDefaults.standard.set(LibrarySongBrowseMode.folder.rawValue, forKey: browseKey)

        let routeSwitch = MacRouteSwitch()
        let window = openWindow(
            SongsFolderPage()
                .environment(library).environment(sources)
                .applyPrimuseEnvironments()
                .environment(\.macDetailBackRouter, routeSwitch)
        )
        defer { closeWindow(window) }
        try await waitUntil("the folder of the located song is open") { routeSwitch.canPopDetail }
        try await scrollToTheEnd(of: window)
        XCTAssertTrue(routeSwitch.canPopDetail, "the bar with the back button has scrolled away")
        for _ in 0..<4 where routeSwitch.canPopDetail {
            XCTAssertTrue(routeSwitch.popDetailIfPossible())
            try await Task.sleep(for: .milliseconds(400))
        }
        XCTAssertFalse(routeSwitch.canPopDetail, "back at the top of Songs")
    }

    private func scrollToTheEnd(of window: NSWindow) async throws {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrollViews(in: $0) }
        }
        func height(_ scroll: NSScrollView) -> CGFloat { scroll.documentView?.frame.height ?? 0 }
        var isLongEnough = false
        for _ in 0..<8 {
            window.contentView?.layoutSubtreeIfNeeded()
            if let scroll = window.contentView.map({ scrollViews(in: $0) })?.max(by: { height($0) < height($1) }) {
                isLongEnough = height(scroll) > scroll.contentSize.height * 3
                scroll.contentView.scroll(to: CGPoint(x: 0, y: max(0, height(scroll) - scroll.contentSize.height)))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        XCTAssertTrue(isLongEnough, "the page has to be long enough to scroll its first row away")
    }
}

/// 歌曲页，一出来就定位到一首歌：按文件夹列着时会打开它所在的文件夹。
private struct SongsFolderPage: View {
    @State private var request: SongLibraryLocationRequest? = SongLibraryLocationRequest(songID: "low-tide-1")

    var body: some View { SongListView(locationRequest: $request) }
}

@MainActor @Observable
private final class PageDrawnBackProbe {
    var folders: [String] = []
    var isLoaded = false
}

/// 登记挂在整页上，页面自己在几种样子之间换。
private struct PageLevelBackPage: View {
    let probe: PageDrawnBackProbe

    var body: some View {
        Group {
            if probe.isLoaded { Text(verbatim: "Loaded") } else { ProgressView() }
        }
        .macDetailBack(probe.folders.isEmpty ? nil : { probe.folders.removeLast() })
    }
}

private struct PageDrawnBackPage: View {
    let probe: PageDrawnBackProbe

    var body: some View {
        if let current = probe.folders.last {
            Button("Back") {}
                .macDetailBack { probe.folders.removeAll { $0 == current } }
        } else {
            Color.clear
        }
    }
}

private class StubMainWindow: NSWindow {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
    }

    override var canBecomeMain: Bool { true }
}

private final class StubSheetWindow: StubMainWindow {
    private let stubParent: NSWindow

    init(parentWindow: NSWindow) {
        self.stubParent = parentWindow
        super.init()
    }

    override var sheetParent: NSWindow? { stubParent }
}

private final class StubWindowWithAttachedSheet: StubMainWindow {
    private let stubSheet: NSWindow

    init(sheet: NSWindow) {
        self.stubSheet = sheet
        super.init()
    }

    override var attachedSheet: NSWindow? { stubSheet }
}

@MainActor
private final class StubSongTableDataSource: NSObject, NSTableViewDataSource {
    let rowCount: Int
    init(rowCount: Int) { self.rowCount = rowCount }
    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }
}
