import AppKit
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class MacShellShortcutsAndGesturesTests: XCTestCase {
    // MARK: - SH-P1-4: Pending main-window command queue & app-level window eligibility

    func testMainWindowCommandQueueQueuesWhileDetachedAndDrainsDeterministicallyOnAttach() {
        let center = NotificationCenter()
        var posted: [(Notification.Name, String?)] = []
        var fullScreenToggleCount = 0
        var scheduledDrains: [@MainActor () -> Void] = []

        let queue = MacMainWindowCommandQueue(
            notificationCenter: center,
            postNotification: { name, object in
                posted.append((name, object as? String))
            },
            onToggleFullScreenPlayer: {
                fullScreenToggleCount += 1
            },
            scheduleDrain: { block in
                scheduledDrains.append(block)
            }
        )

        // Commands enqueued while main window is closed wait until attach and coalesce duplicates.
        queue.enqueue(name: .primuseOpenMacTool, object: MacTool.duplicates.rawValue)
        queue.enqueue(name: .primuseOpenMacTool, object: MacTool.duplicates.rawValue)
        queue.enqueue(name: .primuseOpenListeningStats)
        queue.enqueueToggleFullScreenPlayer()
        queue.enqueueToggleFullScreenPlayer()
        XCTAssertEqual(queue.pendingCount, 3)
        XCTAssertTrue(posted.isEmpty)
        XCTAssertEqual(fullScreenToggleCount, 0)

        let window = StubShellMainWindow()
        queue.attach(window: window)
        XCTAssertTrue(queue.isAttached(to: window))
        XCTAssertEqual(scheduledDrains.count, 1)

        // Executing the scheduled drain flushes commands in FIFO order.
        scheduledDrains.removeFirst()()
        XCTAssertEqual(queue.pendingCount, 0)
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted[0].0, .primuseOpenMacTool)
        XCTAssertEqual(posted[0].1, MacTool.duplicates.rawValue)
        XCTAssertEqual(posted[1].0, .primuseOpenListeningStats)
        XCTAssertNil(posted[1].1)
        XCTAssertEqual(fullScreenToggleCount, 1)

        // Once attached and drained, dispatchOrEnqueue delivers synchronously.
        queue.dispatchOrEnqueue(name: .primuseFocusSearch, for: window)
        XCTAssertEqual(posted.count, 3)
        XCTAssertEqual(posted[2].0, .primuseFocusSearch)

        // Closing the window detaches immediately via willCloseNotification.
        center.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertFalse(queue.isAttached(to: window))

        queue.dispatchOrEnqueue(name: .primuseToggleRecommendationsPanel, for: window)
        XCTAssertEqual(posted.count, 3)
        XCTAssertEqual(queue.pendingCount, 1)
    }

    func testAcceptsAppLevelWindowShortcutAllowsClosedMainAndSettingsWhileBlockingSheetsPanelsAndScrape() {
        XCTAssertTrue(PrimuseAppDelegate.acceptsAppLevelWindowShortcut(in: nil))

        let mainWindow = StubShellMainWindow()
        XCTAssertTrue(PrimuseAppDelegate.acceptsAppLevelWindowShortcut(in: mainWindow))

        let settingsWindow = StubShellMainWindow()
        settingsWindow.setFrameAutosaveName("PrimuseSettings")
        XCTAssertTrue(PrimuseAppDelegate.acceptsAppLevelWindowShortcut(in: settingsWindow))

        let swiftUISettings = StubShellMainWindow()
        swiftUISettings.identifier = NSUserInterfaceItemIdentifier("com_apple_SwiftUI_Settings_window")
        XCTAssertTrue(PrimuseAppDelegate.acceptsAppLevelWindowShortcut(in: swiftUISettings))

        let scrapeWindow = StubShellMainWindow()
        scrapeWindow.setFrameAutosaveName(ScrapeWindowController.frameAutosaveName)
        XCTAssertFalse(PrimuseAppDelegate.acceptsAppLevelWindowShortcut(in: scrapeWindow))

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
            styleMask: [.titled, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        XCTAssertFalse(PrimuseAppDelegate.acceptsAppLevelWindowShortcut(in: panel))

        let sheet = StubShellSheetWindow(parentWindow: settingsWindow)
        XCTAssertFalse(PrimuseAppDelegate.acceptsAppLevelWindowShortcut(in: sheet))

        let hostWithSheet = StubShellHostWithSheetWindow(sheet: sheet)
        hostWithSheet.setFrameAutosaveName("PrimuseSettings")
        XCTAssertFalse(PrimuseAppDelegate.acceptsAppLevelWindowShortcut(in: hostWithSheet))
    }

    // MARK: - SH-P1-5 & NP-P1-10: Full-screen sidebar guard & exit shell synchronization

    func testFullScreenNowPlayingHidesSidebarEvenWhenNotCollapsed() {
        XCTAssertTrue(MacMainWindowNavigation.showsSidebar(
            sidebarCollapsed: false,
            isFullScreenNowPlaying: false
        ))
        XCTAssertFalse(MacMainWindowNavigation.showsSidebar(
            sidebarCollapsed: true,
            isFullScreenNowPlaying: false
        ))
        // Entering full-screen player from library full-screen with sidebar open must hide sidebar.
        XCTAssertFalse(MacMainWindowNavigation.showsSidebar(
            sidebarCollapsed: false,
            isFullScreenNowPlaying: true
        ))
        XCTAssertFalse(MacMainWindowNavigation.showsSidebar(
            sidebarCollapsed: true,
            isFullScreenNowPlaying: true
        ))
    }

    func testFullScreenExitDefersShellRestoreForMusicVideoAndImmersiveStagesOnly() {
        // Music video full-screen defers chrome restoration until didExitFullScreen.
        XCTAssertTrue(MacMainWindowNavigation.shouldDeferFullScreenExitShellRestore(
            isFullScreenNowPlaying: true,
            isMusicVideoActive: true,
            isImmersiveEffectActive: false
        ))
        // Immersive effect full-screen defers chrome restoration until didExitFullScreen.
        XCTAssertTrue(MacMainWindowNavigation.shouldDeferFullScreenExitShellRestore(
            isFullScreenNowPlaying: true,
            isMusicVideoActive: false,
            isImmersiveEffectActive: true
        ))
        // Native dual-pane full-screen restores immediately at willExitFullScreen.
        XCTAssertFalse(MacMainWindowNavigation.shouldDeferFullScreenExitShellRestore(
            isFullScreenNowPlaying: true,
            isMusicVideoActive: false,
            isImmersiveEffectActive: false
        ))
        // Library full-screen (nowPlayingPresented == false) does not defer.
        XCTAssertFalse(MacMainWindowNavigation.shouldDeferFullScreenExitShellRestore(
            isFullScreenNowPlaying: false,
            isMusicVideoActive: true,
            isImmersiveEffectActive: true
        ))
    }

    // MARK: - SH-P1-8: MacLaunchDiagnostics synthesizes fresh sentinel after 8s cleanup

    func testRecordFatalReportSynthesizesFreshSentinelWhenLaunchSentinelWasCleared() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacLaunchDiagnostics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("mac-launch.json", isDirectory: false)
        XCTAssertNil(MacLaunchDiagnostics.loadSentinel(from: url))

        // After 8s launch heartbeat removes the sentinel, recordFatalReport must synthesize one.
        let crashTime = Date(timeIntervalSince1970: 1_750_000_000)
        MacLaunchDiagnostics.recordFatalReport("NSInvalidArgumentException: test crash", at: url, now: crashTime)

        let synthesized = try XCTUnwrap(MacLaunchDiagnostics.loadSentinel(from: url))
        XCTAssertEqual(synthesized.exceptionReport, "NSInvalidArgumentException: test crash")
        XCTAssertFalse(synthesized.version.isEmpty)
        XCTAssertFalse(synthesized.system.isEmpty)
        XCTAssertFalse(synthesized.architecture.isEmpty)
        XCTAssertEqual(synthesized.lastSeenAt.timeIntervalSince1970, crashTime.timeIntervalSince1970, accuracy: 1)

        // When a sentinel already exists, recordFatalReport preserves its original startedAt.
        let earlierStart = Date(timeIntervalSince1970: 1_749_999_990)
        var existing = synthesized
        existing.startedAt = earlierStart
        existing.exceptionReport = nil
        MacLaunchDiagnostics.writeSentinel(existing, to: url)

        let laterCrash = Date(timeIntervalSince1970: 1_750_000_120)
        MacLaunchDiagnostics.recordFatalReport("Second fatal report", at: url, now: laterCrash)

        let updated = try XCTUnwrap(MacLaunchDiagnostics.loadSentinel(from: url))
        XCTAssertEqual(updated.startedAt.timeIntervalSince1970, earlierStart.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(updated.lastSeenAt.timeIntervalSince1970, laterCrash.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(updated.exceptionReport, "Second fatal report")
    }

    // MARK: - SH-P2-2: View menu playback bar mode controller & quick visibility toggle

    func testPlaybackBarMenuControllerPreservesFloatingPreferenceAcrossHideAndShow() {
        let suiteName = "primuse.tests.playbackBarMenu.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var applied: [MacPlaybackBarMode] = []

        // Default remembered in-window mode is .docked.
        XCTAssertEqual(MacPlaybackBarMenuController.rememberedInWindowMode(defaults: defaults), .docked)

        // Selecting .floating remembers .floating.
        MacPlaybackBarMenuController.select(.floating, currentMode: .docked, defaults: defaults) {
            applied.append($0)
        }
        XCTAssertEqual(applied, [.floating])
        XCTAssertEqual(MacPlaybackBarMenuController.rememberedInWindowMode(defaults: defaults), .floating)

        // Quick toggle while floating hides the bar while preserving .floating.
        MacPlaybackBarMenuController.toggleVisibility(currentMode: .floating, defaults: defaults) {
            applied.append($0)
        }
        XCTAssertEqual(applied, [.floating, .hidden])
        XCTAssertEqual(MacPlaybackBarMenuController.rememberedInWindowMode(defaults: defaults), .floating)

        // Quick toggle while hidden restores .floating instead of stomping with .docked.
        MacPlaybackBarMenuController.toggleVisibility(currentMode: .hidden, defaults: defaults) {
            applied.append($0)
        }
        XCTAssertEqual(applied, [.floating, .hidden, .floating])

        // Switching to .docked updates remembered preference back to .docked.
        MacPlaybackBarMenuController.select(.docked, currentMode: .floating, defaults: defaults) {
            applied.append($0)
        }
        MacPlaybackBarMenuController.select(.desktopLyrics, currentMode: .docked, defaults: defaults) {
            applied.append($0)
        }
        MacPlaybackBarMenuController.toggleVisibility(currentMode: .desktopLyrics, defaults: defaults) {
            applied.append($0)
        }
        XCTAssertEqual(applied, [.floating, .hidden, .floating, .docked, .desktopLyrics, .docked])
    }
}

private class StubShellMainWindow: NSWindow {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
    }

    override var canBecomeMain: Bool { true }
}

private final class StubShellSheetWindow: StubShellMainWindow {
    private let stubParent: NSWindow

    init(parentWindow: NSWindow) {
        self.stubParent = parentWindow
        super.init()
    }

    override var sheetParent: NSWindow? { stubParent }
}

private final class StubShellHostWithSheetWindow: StubShellMainWindow {
    private let stubSheet: NSWindow

    init(sheet: NSWindow) {
        self.stubSheet = sheet
        super.init()
    }

    override var attachedSheet: NSWindow? { stubSheet }
}
