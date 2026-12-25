import AppKit
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacShellWindowIdentityTests: XCTestCase {
    // MARK: - SH-P1-1: Main window identification

    func testScrapeWindowV3IsExcludedFromMainWindowAndKeyboardShortcuts() {
        let mainWindow = StubMainWindow()
        XCTAssertTrue(MainWindowIdentity.isMainAppWindow(mainWindow))
        XCTAssertTrue(PrimuseAppDelegate.isMainAppWindow(mainWindow))
        XCTAssertTrue(PrimuseAppDelegate.acceptsKeyboardShortcut(in: mainWindow))

        let scrapeWindow = StubMainWindow()
        scrapeWindow.setFrameAutosaveName(ScrapeWindowController.frameAutosaveName)
        XCTAssertEqual(ScrapeWindowController.frameAutosaveName, "PrimuseScrapeOptions.v3")
        XCTAssertFalse(MainWindowIdentity.isMainAppWindow(scrapeWindow))
        XCTAssertFalse(PrimuseAppDelegate.isMainAppWindow(scrapeWindow))
        XCTAssertFalse(PrimuseAppDelegate.acceptsKeyboardShortcut(in: scrapeWindow))

        for autosaveName in ["PrimuseSettings", "PrimuseUpdateCheck", "PrimuseDiagnostics"] {
            let auxiliary = StubMainWindow()
            auxiliary.setFrameAutosaveName(autosaveName)
            XCTAssertFalse(MainWindowIdentity.isMainAppWindow(auxiliary), "Expected \(autosaveName) to be excluded")
            XCTAssertFalse(PrimuseAppDelegate.acceptsKeyboardShortcut(in: auxiliary))
        }

        let swiftUISettings = StubMainWindow()
        swiftUISettings.identifier = NSUserInterfaceItemIdentifier("com_apple_SwiftUI_Settings_window")
        XCTAssertFalse(MainWindowIdentity.isMainAppWindow(swiftUISettings))
        XCTAssertFalse(PrimuseAppDelegate.acceptsKeyboardShortcut(in: swiftUISettings))

        let miniPlayer = StubMainWindow()
        miniPlayer.setFrameAutosaveName("PrimuseMiniPlayer")
        XCTAssertFalse(MainWindowIdentity.isMainAppWindow(miniPlayer))
        XCTAssertTrue(PrimuseAppDelegate.acceptsKeyboardShortcut(in: miniPlayer))

        let desktopLyrics = StubMainWindow()
        desktopLyrics.setFrameAutosaveName(DesktopLyricsWindowController.frameAutosaveName)
        XCTAssertFalse(MainWindowIdentity.isMainAppWindow(desktopLyrics))
        XCTAssertTrue(PrimuseAppDelegate.acceptsKeyboardShortcut(in: desktopLyrics))

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
            styleMask: [.titled, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        XCTAssertFalse(MainWindowIdentity.isMainAppWindow(panel))
        XCTAssertFalse(PrimuseAppDelegate.acceptsKeyboardShortcut(in: panel))
    }

    // MARK: - SH-P1-2: New playlist description preservation

    func testCreatePlaylistPreservesNormalizedDescription() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacWave1PlaylistDescription-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()

        let created = library.createPlaylist(
            name: "Late Night",
            descriptionText: "  Ambient tracks for coding  "
        )
        XCTAssertEqual(created.name, "Late Night")
        XCTAssertEqual(created.descriptionText, "Ambient tracks for coding")

        let stored = library.playlist(id: created.id)
        XCTAssertEqual(stored?.descriptionText, "Ambient tracks for coding")

        let emptyDesc = library.createPlaylist(name: "Minimal", descriptionText: "   \n  ")
        XCTAssertEqual(emptyDesc.descriptionText, "")
    }

    // MARK: - WIN-P1-2: Full-screen auxiliary collection behavior

    func testDesktopLyricsAndIslandPanelsIncludeFullScreenAuxiliary() {
        let desktopPanel = DesktopLyricsWindowController.makeFloatingPanel(
            initialSize: NSSize(width: 720, height: 180)
        )
        defer {
            desktopPanel.orderOut(nil)
            desktopPanel.close()
        }
        XCTAssertTrue(desktopPanel.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertTrue(desktopPanel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(desktopPanel.collectionBehavior.contains(.stationary))
        XCTAssertTrue(desktopPanel.collectionBehavior.contains(.ignoresCycle))

        let islandPanel = DesktopLyricsIslandController.makeIslandPanel(
            size: CGSize(width: 360, height: 120)
        )
        defer {
            islandPanel.orderOut(nil)
            islandPanel.close()
        }
        XCTAssertTrue(islandPanel.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertTrue(islandPanel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(islandPanel.collectionBehavior.contains(.stationary))
        XCTAssertTrue(islandPanel.collectionBehavior.contains(.ignoresCycle))
    }

    // MARK: - WIN-P1-5: Menu bar cascading submenu dismissal closes only popover

    func testMenuBarCascadingSubmenuDismissalClosesOnlyPopoverNotMainOrSettingsWindow() {
        let spyPopover = SpyPopover()
        let controller = MacMenuBarController(popover: spyPopover)
        let menuBarView = controller.makeMenuBarPlayerView()

        let popoverWindow = SpyWindow(
            contentRect: NSRect(x: 500, y: 500, width: 280, height: 360),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let anchorView = NSView(frame: NSRect(x: 12, y: 120, width: 256, height: 28))
        popoverWindow.contentView?.addSubview(anchorView)
        popoverWindow.orderFront(nil)
        defer { popoverWindow.orderOut(nil) }

        let mainWindow = SpyWindow(
            contentRect: NSRect(x: 100, y: 100, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        mainWindow.orderFront(nil)
        defer { mainWindow.orderOut(nil) }

        let settingsWindow = SpyWindow(
            contentRect: NSRect(x: 160, y: 160, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        settingsWindow.setFrameAutosaveName("PrimuseSettings")
        settingsWindow.orderFront(nil)
        defer { settingsWindow.orderOut(nil) }

        let coordinator = MacCascadingMenuCoordinator()
        defer { coordinator.closeAll() }
        coordinator.attachRoot(window: popoverWindow, onDismissRoot: menuBarView.onClosePopover)

        coordinator.openSubmenuImmediately(
            id: "menuBarEqualizer",
            level: 0,
            anchorView: anchorView,
            colorScheme: .dark
        ) {
            Text("Equalizer").frame(width: 220, height: 140)
        }
        XCTAssertEqual(coordinator.openLevelCount, 1)

        // Clicking inside the menu hierarchy keeps both submenu and popover open.
        coordinator.handleMouseDown(in: popoverWindow)
        XCTAssertEqual(coordinator.openLevelCount, 1)
        XCTAssertEqual(spyPopover.performCloseCount, 0)

        if let submenuPanel = coordinator.submenuPanel(at: 0) {
            coordinator.handleMouseDown(in: submenuPanel)
            XCTAssertEqual(coordinator.openLevelCount, 1)
            XCTAssertEqual(spyPopover.performCloseCount, 0)
        } else {
            XCTFail("Expected submenu panel to be open")
        }

        // Clicking outside on the main window dismisses the submenu and closes only the popover.
        coordinator.handleMouseDown(in: mainWindow)
        XCTAssertEqual(coordinator.openLevelCount, 0)
        XCTAssertEqual(spyPopover.performCloseCount, 1)
        XCTAssertEqual(mainWindow.closeCount, 0)
        XCTAssertEqual(settingsWindow.closeCount, 0)

        // Reopen and click outside on the settings window: still closes only the popover.
        coordinator.openSubmenuImmediately(
            id: "menuBarEqualizer",
            level: 0,
            anchorView: anchorView,
            colorScheme: .dark
        ) {
            Text("Equalizer").frame(width: 220, height: 140)
        }
        XCTAssertEqual(coordinator.openLevelCount, 1)

        coordinator.handleMouseDown(in: settingsWindow)
        XCTAssertEqual(coordinator.openLevelCount, 0)
        XCTAssertEqual(spyPopover.performCloseCount, 2)
        XCTAssertEqual(mainWindow.closeCount, 0)
        XCTAssertEqual(settingsWindow.closeCount, 0)

        // Default MenuBarPlayerView onClosePopover never touches other windows.
        let standaloneView = MenuBarPlayerView()
        standaloneView.onClosePopover()
        XCTAssertEqual(mainWindow.closeCount, 0)
        XCTAssertEqual(settingsWindow.closeCount, 0)
    }
}

// MARK: - Test Doubles

private final class StubMainWindow: NSWindow {
    override var canBecomeMain: Bool { true }
}

private final class SpyWindow: NSWindow {
    var closeCount = 0
    override var canBecomeMain: Bool { true }
    override func close() {
        closeCount += 1
        super.close()
    }
}

private final class SpyPopover: NSPopover {
    var performCloseCount = 0
    override func performClose(_ sender: Any?) {
        performCloseCount += 1
        super.performClose(sender)
    }
}
