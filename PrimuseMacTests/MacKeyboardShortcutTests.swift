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

    func testShiftedNonLetterKeyEventsRestoreUnshiftedBaseCharactersAndRejectReservedScreenshotKeys() throws {
        // US QWERTY Shift+Cmd+3/4/5 report "#"/"$"/"%" in charactersIgnoringModifiers;
        // normalization restores "3"/"4"/"5" so reserved screenshot validation blocks them.
        let usTable: [UInt16: String] = [18: "1", 20: "3", 21: "4", 23: "5", 33: "[", 48: "\t"]
        XCTAssertEqual(
            MacKeyboardShortcut.normalizedKeyEquivalent(raw: "#", keyCode: 20, hasShift: true, translateUnshifted: { usTable[$0] }),
            "3"
        )
        XCTAssertEqual(
            MacKeyboardShortcut.normalizedKeyEquivalent(raw: "$", keyCode: 21, hasShift: true, translateUnshifted: { usTable[$0] }),
            "4"
        )
        XCTAssertEqual(
            MacKeyboardShortcut.normalizedKeyEquivalent(raw: "%", keyCode: 23, hasShift: true, translateUnshifted: { usTable[$0] }),
            "5"
        )
        XCTAssertEqual(
            MacKeyboardShortcut.normalizedKeyEquivalent(raw: "!", keyCode: 18, hasShift: true, translateUnshifted: { usTable[$0] }),
            "1"
        )
        XCTAssertEqual(
            MacKeyboardShortcut.normalizedKeyEquivalent(raw: "{", keyCode: 33, hasShift: true, translateUnshifted: { usTable[$0] }),
            "["
        )
        XCTAssertEqual(
            MacKeyboardShortcut.normalizedKeyEquivalent(raw: "\u{19}", keyCode: 48, hasShift: true, translateUnshifted: { usTable[$0] }),
            "\t"
        )
        // Letters, AZERTY digits, space, and arrows stay untouched.
        XCTAssertEqual(
            MacKeyboardShortcut.normalizedKeyEquivalent(raw: "S", keyCode: 1, hasShift: true, translateUnshifted: { _ in "x" }),
            "S"
        )
        XCTAssertEqual(
            MacKeyboardShortcut.normalizedKeyEquivalent(raw: "3", keyCode: 20, hasShift: true, translateUnshifted: { _ in "\"" }),
            "3"
        )
        XCTAssertEqual(
            MacKeyboardShortcut.normalizedKeyEquivalent(raw: "\u{F703}", keyCode: 124, hasShift: true, translateUnshifted: { _ in "x" }),
            "\u{F703}"
        )

        let shiftCmd3 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "#",
            charactersIgnoringModifiers: "#",
            isARepeat: false,
            keyCode: 20
        ))
        let captured3 = MacKeyboardShortcut.appKitShortcut(from: shiftCmd3)
        XCTAssertEqual(MacGlobalHotKeyPolicy.validate(captured3), .reserved)

        let shiftCmd1 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "!",
            charactersIgnoringModifiers: "!",
            isARepeat: false,
            keyCode: 18
        ))
        let captured1 = MacKeyboardShortcut.appKitShortcut(from: shiftCmd1)
        XCTAssertEqual(captured1.keyCode, 18)
        XCTAssertNotEqual(captured1.keyEquivalent, "!")
    }

    func testSettingsAndClosedMainWindowKeepModifiedAppLevelMenuShortcutsUnlessEditingOrRecording() {
        let suiteName = "primuse.tests.macShortcutsAppLevel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacKeyboardShortcutStore(
            defaults: defaults,
            observesWindowContext: false,
            acceptsWindow: PrimuseAppDelegate.acceptsKeyboardShortcut(in:),
            acceptsAppLevelWindow: PrimuseAppDelegate.acceptsAppLevelWindowShortcut(in:)
        )

        // Main window closed (keyWindow == nil): app-level shortcuts stay enabled, main-window ones stay nil.
        store.observeKeyWindow(nil)
        XCTAssertFalse(store.isEligibleWindow)
        XCTAssertTrue(store.allowsAppLevelWindowShortcuts)
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .openMainWindow))
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .showMiniPlayer))
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .showDesktopLyrics))
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .toggleFullScreenPlayer))
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .openEqualizer))
        XCTAssertNil(store.menuKeyboardShortcut(for: .previousTrack))
        XCTAssertNil(store.menuKeyboardShortcut(for: .focusSearch))

        // Settings window focused (not editing text, not recording): same app-level allowance.
        let settingsWindow = StubMainWindow()
        settingsWindow.setFrameAutosaveName("PrimuseSettings")
        let searchField = NSTextField(frame: NSRect(x: 12, y: 12, width: 200, height: 24))
        searchField.isEditable = true
        settingsWindow.contentView?.addSubview(searchField)

        store.observeKeyWindow(settingsWindow)
        XCTAssertFalse(store.isEligibleWindow)
        XCTAssertTrue(store.allowsAppLevelWindowShortcuts)
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .openMainWindow))
        XCTAssertNil(store.menuKeyboardShortcut(for: .previousTrack))

        // Focusing a text field in Settings suspends even app-level shortcuts.
        XCTAssertTrue(settingsWindow.makeFirstResponder(searchField))
        XCTAssertTrue(store.isEditingText)
        XCTAssertNil(store.menuKeyboardShortcut(for: .openMainWindow))
        XCTAssertTrue(settingsWindow.makeFirstResponder(nil))
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .openMainWindow))

        // Recording a shortcut in Settings suspends even app-level shortcuts.
        store.recordingAction = .openMainWindow
        XCTAssertNil(store.menuKeyboardShortcut(for: .openMainWindow))
        store.recordingAction = nil
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .openMainWindow))

        // Scrape window, panels, and sheets remain blocked for all shortcuts.
        let scrapeWindow = StubMainWindow()
        scrapeWindow.setFrameAutosaveName(ScrapeWindowController.frameAutosaveName)
        store.observeKeyWindow(scrapeWindow)
        XCTAssertFalse(store.allowsAppLevelWindowShortcuts)
        XCTAssertNil(store.menuKeyboardShortcut(for: .openMainWindow))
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
