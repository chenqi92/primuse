#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class ShellChromeAndFloatingWindowsTests: XCTestCase {
    private final class StubHotKeyRegistrar: MacGlobalHotKeyRegistrar {
        var onHotKeyPressed: (@MainActor (UInt32) -> Void)?
        var registered: [UInt32: (keyCode: UInt32, modifiers: UInt32)] = [:]

        func installHandlerIfNeeded() {}

        func register(keyCode: UInt32, carbonModifiers: UInt32, identifier: UInt32) -> OSStatus {
            registered[identifier] = (keyCode, carbonModifiers)
            return noErr
        }

        func unregisterAll() {
            registered.removeAll()
        }

        func tearDown() {
            registered.removeAll()
        }
    }

    private class StubEligibleMainWindow: NSWindow {
        init() {
            super.init(
                contentRect: NSRect(x: 40, y: 40, width: 720, height: 480),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            isReleasedWhenClosed = false
        }

        override var canBecomeMain: Bool { true }
    }

    private final class StubWindowWithSheet: StubEligibleMainWindow {
        private let sheetWindow: NSWindow

        init(sheetWindow: NSWindow) {
            self.sheetWindow = sheetWindow
            super.init()
        }

        override var attachedSheet: NSWindow? { sheetWindow }
    }

    func testTitleBarClampedSearchBoxWidthAvoidsTrailingOverlapAtHalfScreen() {
        // Before first layout pass, fallback maximum width is 380pt.
        XCTAssertEqual(
            PMTitleBar.clampedSearchBoxWidth(containerWidth: 0, leadingWidth: 86, trailingWidth: 128),
            380
        )
        // 14" half-screen (756pt window - 28pt horizontal padding = 728pt) with Add Source pill (~238pt trailing).
        let halfScreenWithAddSource = PMTitleBar.clampedSearchBoxWidth(
            containerWidth: 728,
            leadingWidth: 86,
            trailingWidth: 238
        )
        XCTAssertEqual(halfScreenWithAddSource, 228)
        XCTAssertLessThanOrEqual(728 / 2 + halfScreenWithAddSource / 2 + 12, 728 - 238)

        // 14" half-screen with normal 4-button trailing cluster (128pt) keeps 380pt max.
        XCTAssertEqual(
            PMTitleBar.clampedSearchBoxWidth(containerWidth: 728, leadingWidth: 86, trailingWidth: 128),
            380
        )
        // Narrow container clamps down to the 200pt usable floor.
        XCTAssertEqual(
            PMTitleBar.clampedSearchBoxWidth(containerWidth: 500, leadingWidth: 86, trailingWidth: 160),
            200
        )
    }

    func testWindowMoveSuppressionUsesNonDraggableHitRegionWithoutMutatingWindowIsMovable() {
        let window = StubEligibleMainWindow()
        defer { window.close() }
        XCTAssertTrue(window.isMovable)

        let suppression = PMWindowMoveSuppressionView(frame: NSRect(x: 100, y: 440, width: 240, height: 36))
        XCTAssertFalse(suppression.mouseDownCanMoveWindow)
        window.contentView?.addSubview(suppression)
        XCTAssertTrue(window.isMovable)

        suppression.removeFromSuperview()
        XCTAssertTrue(window.isMovable)
    }

    func testFullScreenPlayerShortcutRemainsActiveDuringMainWindowTextEditingOnly() throws {
        let suite = "ShellChromeTests.shortcuts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let mainWindow = StubEligibleMainWindow()
        defer { mainWindow.close() }
        let searchField = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        searchField.isEditable = true
        mainWindow.contentView?.addSubview(searchField)

        let store = MacKeyboardShortcutStore(
            defaults: defaults,
            observesWindowContext: false,
            acceptsWindow: PrimuseAppDelegate.acceptsKeyboardShortcut(in:),
            acceptsAppLevelWindow: PrimuseAppDelegate.acceptsAppLevelWindowShortcut(in:)
        )
        store.observeKeyWindow(mainWindow)

        XCTAssertTrue(mainWindow.makeFirstResponder(searchField))
        XCTAssertTrue(store.isEditingText)
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .toggleFullScreenPlayer))
        XCTAssertNil(store.menuKeyboardShortcut(for: .previousTrack))
        XCTAssertNil(store.menuKeyboardShortcut(for: .focusSearch))
        XCTAssertNil(store.menuKeyboardShortcut(for: .navigateBack))

        // Recording still suspends ⌃⌘F so the user can record it.
        store.recordingAction = .toggleFullScreenPlayer
        XCTAssertNil(store.menuKeyboardShortcut(for: .toggleFullScreenPlayer))
        store.recordingAction = nil
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .toggleFullScreenPlayer))

        // Settings window text editing still suspends app-level shortcuts.
        let settingsWindow = StubEligibleMainWindow()
        defer { settingsWindow.close() }
        settingsWindow.setFrameAutosaveName(SettingsWindowController.frameAutosaveName)
        let settingsSearch = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        settingsSearch.isEditable = true
        settingsWindow.contentView?.addSubview(settingsSearch)
        store.observeKeyWindow(settingsWindow)
        XCTAssertTrue(settingsWindow.makeFirstResponder(settingsSearch))
        XCTAssertNil(store.menuKeyboardShortcut(for: .toggleFullScreenPlayer))
    }

    func testGlobalHotKeyControllerScopesResignObserverToHostWindowAndReloadsFromDefaults() throws {
        let suite = "ShellChromeTests.hotKeys.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let center = NotificationCenter()
        let registrar = StubHotKeyRegistrar()
        let controller = MacGlobalHotKeyController(
            defaults: defaults,
            notificationCenter: center,
            registrar: registrar,
            performAction: { _ in },
            cancelInAppRecording: {}
        )
        controller.start()

        let hostWindow = StubEligibleMainWindow()
        let auxiliaryWindow = StubEligibleMainWindow()
        defer {
            hostWindow.close()
            auxiliaryWindow.close()
            controller.stop()
        }

        controller.beginRecording(.playPause, hostWindow: hostWindow)
        XCTAssertEqual(controller.recordingAction, .playPause)

        // Another window resigning key must NOT cancel recording in hostWindow.
        center.post(name: NSWindow.didResignKeyNotification, object: auxiliaryWindow)
        XCTAssertEqual(controller.recordingAction, .playPause)

        // Host window resigning key cancels recording.
        center.post(name: NSWindow.didResignKeyNotification, object: hostWindow)
        XCTAssertNil(controller.recordingAction)

        let shortcut = MacKeyboardShortcut(
            keyCode: 35,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.optionModifier,
            keyEquivalent: "p"
        )
        let encoded = try XCTUnwrap(MacGlobalHotKeyPolicy.encode(
            MacGlobalHotKeyConfiguration(isEnabled: true, bindings: [.playPause: shortcut])
        ))
        defaults.set(encoded, forKey: MacGlobalHotKeyPolicy.storageKey)

        controller.beginRecording(.nextTrack, hostWindow: hostWindow)
        controller.reloadFromDefaults()
        XCTAssertNil(controller.recordingAction)
        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(controller.shortcut(for: .playPause), shortcut)
        XCTAssertNotNil(registrar.registered[MacGlobalHotKeyAction.playPause.hotKeyIdentifier])
    }

    func testOfflineSettingsCatalogIncludesGlobalHotKeysAsJSONSettingAndRoundTrips() throws {
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(MacGlobalHotKeyPolicy.storageKey))
        XCTAssertTrue(OfflineSettingsCatalog.jsonKeys.contains(MacGlobalHotKeyPolicy.storageKey))

        let sourceSuite = "ShellChromeTests.offlineSrc.\(UUID().uuidString)"
        let destSuite = "ShellChromeTests.offlineDst.\(UUID().uuidString)"
        let sourceDefaults = try XCTUnwrap(UserDefaults(suiteName: sourceSuite))
        let destDefaults = try XCTUnwrap(UserDefaults(suiteName: destSuite))
        defer {
            sourceDefaults.removePersistentDomain(forName: sourceSuite)
            destDefaults.removePersistentDomain(forName: destSuite)
        }

        let binding = MacKeyboardShortcut(
            keyCode: 40,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.controlModifier,
            keyEquivalent: "k"
        )
        let config = MacGlobalHotKeyConfiguration(isEnabled: true, bindings: [.nextTrack: binding])
        sourceDefaults.set(try XCTUnwrap(MacGlobalHotKeyPolicy.encode(config)), forKey: MacGlobalHotKeyPolicy.storageKey)

        let snapshot = try OfflineSettingsBackupService.snapshot(defaults: sourceDefaults, sharedDefaults: nil)
        let validated = try OfflineSettingsBackupService.validate(snapshot)
        let cloud = CloudKVSSync(store: nil, defaults: destDefaults, observing: nil)
        try OfflineSettingsBackupService.restorePreferences(
            validated,
            defaults: destDefaults,
            cloud: cloud,
            sharedDefaults: nil
        )

        let restored = MacGlobalHotKeyPolicy.decode(destDefaults.data(forKey: MacGlobalHotKeyPolicy.storageKey))
        XCTAssertEqual(restored, config)
    }

    func testSidebarInstantPressConvertsSuperviewCoordinatesAndDefersActionAsynchronously() throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 120))
        let pressView = MacSidebarInstantPressOverlay.PressNSView(
            frame: NSRect(x: 40, y: 30, width: 120, height: 28)
        )
        container.addSubview(pressView)

        var pressCount = 0
        pressView.onPress = { pressCount += 1 }

        func mouseDown(eventNumber: Int, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 80, y: 44),
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: eventNumber,
                clickCount: 1,
                pressure: 1
            ))
        }

        // Point (20, 15) is inside pressView.bounds (0..120, 0..28) if unconverted,
        // but outside pressView.frame (40..160, 30..58) in superview coordinates.
        XCTAssertFalse(pressView.handleHitTest(
            pointInSuperview: NSPoint(x: 20, y: 15),
            event: try mouseDown(eventNumber: 1)
        ))
        XCTAssertEqual(pressCount, 0)

        // Control-click opens context menu and must not trigger instant route press.
        XCTAssertFalse(pressView.handleHitTest(
            pointInSuperview: NSPoint(x: 80, y: 44),
            event: try mouseDown(eventNumber: 2, modifiers: .control)
        ))

        let click = try mouseDown(eventNumber: 3)
        XCTAssertTrue(pressView.handleHitTest(pointInSuperview: NSPoint(x: 80, y: 44), event: click))
        XCTAssertEqual(pressCount, 1)
        // Repeated hitTest pass for the same eventNumber is deduplicated.
        XCTAssertFalse(pressView.handleHitTest(pointInSuperview: NSPoint(x: 80, y: 44), event: click))
        XCTAssertEqual(pressCount, 1)
    }

    func testBottomBarToggleNowPlayingMatchesShortcutGuardsAndClearsCompetingPanels() {
        var nowPlaying = false
        var recommendations = true
        var effectPicker = true

        XCTAssertFalse(MacBottomBarSlot.toggleNowPlaying(
            hasCurrentSong: false,
            nowPlayingPresented: &nowPlaying,
            showsRecommendationsPanel: &recommendations,
            showsFullscreenEffectPicker: &effectPicker
        ))
        XCTAssertFalse(nowPlaying)
        XCTAssertTrue(recommendations)

        XCTAssertTrue(MacBottomBarSlot.toggleNowPlaying(
            hasCurrentSong: true,
            nowPlayingPresented: &nowPlaying,
            showsRecommendationsPanel: &recommendations,
            showsFullscreenEffectPicker: &effectPicker
        ))
        XCTAssertTrue(nowPlaying)
        XCTAssertFalse(recommendations)
        XCTAssertFalse(effectPicker)

        // Closing remains allowed even if playback cleared while open.
        effectPicker = true
        XCTAssertTrue(MacBottomBarSlot.toggleNowPlaying(
            hasCurrentSong: false,
            nowPlayingPresented: &nowPlaying,
            showsRecommendationsPanel: &recommendations,
            showsFullscreenEffectPicker: &effectPicker
        ))
        XCTAssertFalse(nowPlaying)
        XCTAssertFalse(effectPicker)
    }

    func testWindowResolverHorizontalDragScrollDiagnosticsAndLazyIconObservers() throws {
        let window = StubEligibleMainWindow()
        defer { window.close() }

        var resolvedWindows: [NSWindow?] = []
        let resolver = PMWindowResolver.ResolverNSView(frame: .zero)
        resolver.onResolve = { resolvedWindows.append($0) }
        window.contentView?.addSubview(resolver)
        // Repeated update while attached to the same window must not schedule duplicate callbacks.
        resolver.reportWindowIfNeeded()

        let attachExp = expectation(description: "window resolved")
        DispatchQueue.main.async { attachExp.fulfill() }
        wait(for: [attachExp], timeout: 1.0)
        XCTAssertEqual(resolvedWindows.count, 1)
        XCTAssertTrue(resolvedWindows.first ?? nil === window)

        // PMHorizontalDragScroll dismantleNSView removes gesture recognizer and resets installation marker.
        let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        scrollView.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 80))
        let baselineRecognizerCount = scrollView.gestureRecognizers.count
        let dragRepresentable = PMHorizontalDragScroll()
        let coordinator = dragRepresentable.makeCoordinator()
        let probe = PMHorizontalDragScroll.ProbeView(frame: .zero)
        wrapper.addSubview(scrollView)
        wrapper.addSubview(probe)
        dragRepresentable.attach(to: probe, coordinator: coordinator)
        XCTAssertEqual(scrollView.gestureRecognizers.count, baselineRecognizerCount + 1)
        PMHorizontalDragScroll.dismantleNSView(probe, coordinator: coordinator)
        XCTAssertEqual(scrollView.gestureRecognizers.count, baselineRecognizerCount)
        XCTAssertNil(coordinator.scrollView)

        // MacHomePerformanceDiagnostics cleans up its CFRunLoopObserver on deinit.
        var diagnostics: MacHomePerformanceDiagnostics? = MacHomePerformanceDiagnostics(
            applicationIsActive: { true },
            emit: { _ in }
        )
        diagnostics?.setVisible(true)
        diagnostics?.setActive(true)
        XCTAssertEqual(diagnostics?.isMonitoring, true)
        diagnostics = nil

        // MacUIPreferences registers icon-style observers lazily only for alternate icons.
        let suite = "ShellChromeTests.prefs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = MacUIPreferences(defaults: defaults)
        preferences.applyAppIcon()
        XCTAssertFalse(preferences.hasActiveIconStyleObservers)
        preferences.appIconID = "AppIcon20"
        XCTAssertTrue(preferences.hasActiveIconStyleObservers)
        preferences.appIconID = ""
        XCTAssertFalse(preferences.hasActiveIconStyleObservers)
    }

    func testRouteSwitchPrunesDeletedSourceHighlightsAndHistory() {
        let routeSwitch = MacRouteSwitch(initial: .home)
        _ = routeSwitch.rowHighlight(for: .source("deleted-src"))
        _ = routeSwitch.rowHighlight(for: .source("kept-src"))
        routeSwitch.recordTransition(from: .home, to: .source("deleted-src"))
        routeSwitch.recordTransition(from: .source("deleted-src"), to: .source("kept-src"))
        _ = routeSwitch.popBack(current: .source("kept-src"))

        XCTAssertTrue(routeSwitch.hasRowHighlight(for: .source("deleted-src")))
        XCTAssertTrue(routeSwitch.hasRowHighlight(for: .source("kept-src")))

        routeSwitch.pruneSourceRowHighlights(validSourceIDs: ["kept-src"])
        XCTAssertFalse(routeSwitch.hasRowHighlight(for: .source("deleted-src")))
        XCTAssertTrue(routeSwitch.hasRowHighlight(for: .source("kept-src")))
        XCTAssertFalse(routeSwitch.backStack.contains(.source("deleted-src")))
        XCTAssertFalse(routeSwitch.forwardStack.contains(.source("deleted-src")))
    }

    func testSettingsWindowConfigurationPreservesAutosaveFrameTitleAndSheetGuard() {
        let autosave = "ShellChromeTests.Settings.\(UUID().uuidString)"
        defer { NSWindow.removeFrame(usingName: autosave) }

        let seed = NSWindow(
            contentRect: NSRect(x: 120, y: 140, width: 1080, height: 780),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        seed.isReleasedWhenClosed = false
        seed.saveFrame(usingName: autosave)
        seed.close()

        let restored = NSWindow(
            contentRect: NSRect(origin: .zero, size: SettingsWindowController.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        defer { restored.close() }
        let host = ScrapeWindowController.makeWindowSizedHost(
            Color.clear.frame(width: 200, height: 120)
        )
        SettingsWindowController.configureWindow(restored, host: host, autosaveName: autosave)

        XCTAssertFalse(restored.title.isEmpty)
        let contentSize = restored.contentRect(forFrameRect: restored.frame).size
        XCTAssertEqual(contentSize.width, 1080, accuracy: 2)
        XCTAssertEqual(contentSize.height, 780, accuracy: 2)
        XCTAssertTrue(SettingsWindowController.canCloseWindow(restored))

        let sheetDummy = StubEligibleMainWindow()
        let windowWithSheet = StubWindowWithSheet(sheetWindow: sheetDummy)
        defer {
            windowWithSheet.close()
            sheetDummy.close()
        }
        XCTAssertFalse(SettingsWindowController.canCloseWindow(windowWithSheet))
    }

    func testDesktopLyricsAndIslandPausePointerTrackingOnSleepAndGatePollTimer() throws {
        let unlockedPanel = DesktopLyricsWindowController.makeFloatingPanel(
            initialSize: NSSize(width: 80, height: 40),
            locked: false,
            clickThrough: false,
            layout: .dual
        )
        defer { unlockedPanel.close() }
        XCTAssertEqual(unlockedPanel.minSize, NSSize(width: 360, height: 140))
        unlockedPanel.ignoresMouseEvents = false
        XCTAssertTrue(unlockedPanel.canBecomeKey)
        unlockedPanel.ignoresMouseEvents = true
        XCTAssertFalse(unlockedPanel.canBecomeKey)

        let lockedPanel = DesktopLyricsWindowController.makeFloatingPanel(
            initialSize: NSSize(width: 500, height: 180),
            locked: true,
            clickThrough: false,
            layout: .vertical
        )
        defer { lockedPanel.close() }
        XCTAssertEqual(lockedPanel.minSize, NSSize(width: 260, height: 220))
        lockedPanel.ignoresMouseEvents = false
        XCTAssertFalse(lockedPanel.canBecomeKey)

        let suite = "ShellChromeTests.desktopLyrics.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sleepCenter = NotificationCenter()
        let controller = DesktopLyricsWindowController(
            defaults: defaults,
            restoreOnLaunch: false,
            workspaceNotificationCenter: sleepCenter
        )
        controller.show(notifyUser: false)
        defer { controller.hide(notifyUser: false) }

        XCTAssertTrue(controller.hasActivePointerMonitors)
        // Idle unhovered panel must NOT run the 0.3s fallback timer unless engaged.
        if !DesktopLyricsInteraction.shared.engaged {
            XCTAssertFalse(controller.isPointerPollTimerRunning)
        }

        sleepCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertTrue(controller.isDisplayOrSystemSleeping)
        XCTAssertFalse(controller.hasActivePointerMonitors)
        XCTAssertFalse(controller.isPointerPollTimerRunning)

        sleepCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        XCTAssertFalse(controller.isDisplayOrSystemSleeping)
        XCTAssertTrue(controller.hasActivePointerMonitors)

        MacLyricsVisibilityPreferences.setDesktopVisible(false, in: defaults)
        controller.syncVisibilityFromDefaults()
        XCTAssertEqual(controller.currentPanel?.isVisible, false)

        let island = DesktopLyricsIslandController(
            defaults: defaults,
            workspaceNotificationCenter: sleepCenter
        )
        island.state.holdsExpansion = true
        XCTAssertTrue(island.shouldHoldAutoCollapse)
        island.state.holdsExpansion = false
    }

    func testFloatingSurfacesPoliciesMetadataThumbnailAndIslandDisplayTarget() throws {
        // MacMiniPlayerView lyrics pipeline only runs in expanded .lyrics mode outside live radio.
        XCTAssertFalse(MacMiniPlayerView.isLyricsPipelineActive(bottomMode: .none, isLiveRadio: false))
        XCTAssertFalse(MacMiniPlayerView.isLyricsPipelineActive(bottomMode: .queue, isLiveRadio: false))
        XCTAssertFalse(MacMiniPlayerView.isLyricsPipelineActive(bottomMode: .lyrics, isLiveRadio: true))
        XCTAssertTrue(MacMiniPlayerView.isLyricsPipelineActive(bottomMode: .lyrics, isLiveRadio: false))

        // MenuBarPlayerView keeps open floating-lyrics controls accessible during live radio so users can close them.
        let radioOpenControls = MenuBarPlayerView.floatingLyricsControlsVisibility(
            isLiveRadio: true,
            desktopLyricsVisible: true,
            desktopLyricsLocked: false,
            desktopLyricsClickThrough: true,
            desktopLyricsIslandVisible: true,
            menuBarLyricsEnabled: false
        )
        XCTAssertTrue(radioOpenControls.showsDesktopLyricsToggle)
        XCTAssertFalse(radioOpenControls.showsDesktopLyricsLock)
        XCTAssertTrue(radioOpenControls.showsDesktopLyricsClickThrough)
        XCTAssertTrue(radioOpenControls.showsLyricsIslandToggle)
        XCTAssertFalse(radioOpenControls.showsMenuBarLyricsToggle)

        // MenuBarPlayerView metadata parity across live radio, audiobook, and music.
        let radioMeta = MenuBarPlayerView.resolveDisplayMetadata(
            isLiveRadio: true, isSpokenWord: false,
            radioStationName: "Jazz FM", radioMetadataTitle: "Miles Davis - So What",
            spokenBookTitle: nil, spokenPartTitle: nil, spokenAuthor: nil,
            songTitle: "Fallback", artistName: nil, albumTitle: nil
        )
        XCTAssertEqual(radioMeta, .init(title: "Jazz FM", subtitle: "Miles Davis - So What", detail: nil))

        let bookMeta = MenuBarPlayerView.resolveDisplayMetadata(
            isLiveRadio: false, isSpokenWord: true,
            radioStationName: nil, radioMetadataTitle: nil,
            spokenBookTitle: "Dune", spokenPartTitle: "Chapter 3", spokenAuthor: "Frank Herbert",
            songTitle: "03.m4b", artistName: "Frank Herbert", albumTitle: "Dune"
        )
        XCTAssertEqual(bookMeta, .init(title: "Dune", subtitle: "Chapter 3", detail: "Frank Herbert"))

        // Dynamic desktop lyrics lock hint & preset color accessibility labels.
        XCTAssertEqual(
            DesktopLyricsView.lockedHintText(
                shortcutDisplay: "⌃⌥⌘K",
                localizedTemplate: "Locked · ⌘⇧L to unlock",
                localizedLockedTitle: "Desktop lyrics locked"
            ),
            "Locked · ⌃⌥⌘K to unlock"
        )
        XCTAssertEqual(
            DesktopLyricsView.lockedHintText(
                shortcutDisplay: nil,
                localizedTemplate: "Locked · ⌘⇧L to unlock",
                localizedLockedTitle: "Desktop lyrics locked"
            ),
            "Desktop lyrics locked"
        )
        XCTAssertEqual(DesktopLyricsView.presetColors.count, 9)

        // IslandScrubber adjustable seek clamping.
        XCTAssertEqual(IslandScrubber.adjustedSeekTime(current: 15, duration: 120, isIncrement: true), 25)
        XCTAssertEqual(IslandScrubber.adjustedSeekTime(current: 4, duration: 120, isIncrement: false), 0)
        XCTAssertNil(IslandScrubber.adjustedSeekTime(current: 0, duration: 0, isIncrement: true))

        // MacMenuBarController 36px off-main-thread thumbnail downsampling.
        let largeImage = NSImage(size: NSSize(width: 256, height: 256))
        largeImage.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 256, height: 256).fill()
        largeImage.unlockFocus()
        let tiff = try XCTUnwrap(largeImage.tiffRepresentation)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let thumbnail = try XCTUnwrap(MacMenuBarController.downsampledThumbnailImage(from: png))
        XCTAssertEqual(thumbnail.size, NSSize(width: 18, height: 18))
        let thumbBitmap = try XCTUnwrap(thumbnail.representations.first as? NSBitmapImageRep)
        XCTAssertLessThanOrEqual(thumbBitmap.pixelsWide, 36)
        XCTAssertLessThanOrEqual(thumbBitmap.pixelsHigh, 36)

        // DesktopLyricsIslandController target display ID preference & safe disconnected fallback.
        let suite = "ShellChromeTests.islandDisplay.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertNil(DesktopLyricsIslandController.preferredDisplayID(in: defaults))
        defaults.set(202, forKey: DesktopLyricsIslandController.preferredDisplayIDKey)
        XCTAssertEqual(DesktopLyricsIslandController.preferredDisplayID(in: defaults), 202)
        defaults.set("303", forKey: DesktopLyricsIslandController.preferredDisplayIDKey)
        XCTAssertEqual(DesktopLyricsIslandController.preferredDisplayID(in: defaults), 303)
        defaults.set(0, forKey: DesktopLyricsIslandController.preferredDisplayIDKey)
        XCTAssertNil(DesktopLyricsIslandController.preferredDisplayID(in: defaults))

        XCTAssertEqual(
            DesktopLyricsIslandController.resolveTargetScreenIndex(
                displayIDs: [101, 202],
                hasTopSafeArea: [true, false],
                preferredDisplayID: 202,
                lastDisplayID: 101
            ),
            1
        )
        XCTAssertEqual(
            DesktopLyricsIslandController.resolveTargetScreenIndex(
                displayIDs: [101, 202],
                hasTopSafeArea: [false, true],
                preferredDisplayID: 999,
                lastDisplayID: nil
            ),
            1
        )
    }
}
#endif
