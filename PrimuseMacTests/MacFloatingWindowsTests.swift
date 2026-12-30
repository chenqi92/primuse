import AppKit
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacFloatingWindowsTests: XCTestCase {
    // MARK: - WIN-P1-1: Island window level and T-shape silhouette contour

    func testIslandWindowLevelUsesFloatingWhenNotAlwaysOnTopAndAboveStatusBarWhenAlwaysOnTop() {
        let nonPinned = DesktopLyricsIslandController.windowLevel(alwaysOnTop: false)
        let pinned = DesktopLyricsIslandController.windowLevel(alwaysOnTop: true)

        XCTAssertEqual(nonPinned, .floating)
        XCTAssertLessThan(nonPinned.rawValue, NSWindow.Level.mainMenu.rawValue)
        XCTAssertEqual(pinned.rawValue, NSWindow.Level.statusBar.rawValue + 1)
        XCTAssertGreaterThan(pinned.rawValue, NSWindow.Level.statusBar.rawValue)
    }

    func testNotchedCollapsedSilhouetteCarvesStepOutsideTopWingsToKeepMenuBarVisible() {
        let rect = CGRect(x: 0, y: 0, width: 574, height: 62)
        let silhouette = IslandSilhouette(
            bottomRadius: 15,
            shoulder: 7,
            topWidth: 261,
            stepHeight: 32
        )
        let path = silhouette.path(in: rect)

        // Top-band areas to the left and right of compactMinWidth (over menu bar items) stay transparent.
        XCTAssertFalse(path.contains(CGPoint(x: 40, y: 16)))
        XCTAssertFalse(path.contains(CGPoint(x: 534, y: 16)))

        // Top wings and hardware notch span remain filled.
        XCTAssertTrue(path.contains(CGPoint(x: 170, y: 16)))
        XCTAssertTrue(path.contains(CGPoint(x: 287, y: 16)))
        XCTAssertTrue(path.contains(CGPoint(x: 400, y: 16)))

        // Wide lyric strip below topBand stays filled across its full width.
        XCTAssertTrue(path.contains(CGPoint(x: 40, y: 47)))
        XCTAssertTrue(path.contains(CGPoint(x: 287, y: 47)))
        XCTAssertTrue(path.contains(CGPoint(x: 534, y: 47)))

        // When expanded (topWidth matches body width), the uniform card fills the top band across width.
        let expanded = IslandSilhouette(
            bottomRadius: 26,
            shoulder: 12,
            topWidth: 454,
            stepHeight: 32
        ).path(in: CGRect(x: 0, y: 0, width: 478, height: 182))
        XCTAssertTrue(expanded.contains(CGPoint(x: 40, y: 20)))
        XCTAssertTrue(expanded.contains(CGPoint(x: 438, y: 20)))
    }

    // MARK: - WIN-P1-3: Mini player double-click zoom/minimize protection

    func testMiniPlayerPanelBlocksTitleBarDoubleClickZoomAndMinimize() {
        let panel = MiniPlayerWindowController.makeMiniPlayerPanel()
        defer { panel.close() }

        XCTAssertFalse(panel.styleMask.contains(.resizable))
        XCTAssertFalse(panel.styleMask.contains(.miniaturizable))
        XCTAssertFalse(PMWindowZoomController.canPerformTitleBarDoubleClick(on: panel, action: .zoom))
        XCTAssertFalse(PMWindowZoomController.canPerformTitleBarDoubleClick(on: panel, action: .minimize))
        XCTAssertFalse(PMWindowZoomController.canPerformTitleBarDoubleClick(on: panel, action: .none))

        let initialFrame = NSRect(
            x: 120,
            y: 140,
            width: MiniPlayerWindowController.fixedWidth,
            height: MiniPlayerWindowController.collapsedHeight
        )
        panel.setFrame(initialFrame, display: false)
        PMWindowZoomController.toggle(panel)
        XCTAssertEqual(panel.frame, initialFrame)

        let regularWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 900, height: 600),
            styleMask: [.titled, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        regularWindow.isReleasedWhenClosed = false
        defer { regularWindow.close() }
        XCTAssertTrue(PMWindowZoomController.canPerformTitleBarDoubleClick(on: regularWindow, action: .zoom))
        XCTAssertTrue(PMWindowZoomController.canPerformTitleBarDoubleClick(on: regularWindow, action: .minimize))
        XCTAssertFalse(PMWindowZoomController.canPerformTitleBarDoubleClick(on: regularWindow, action: .none))
    }

    func testWindowDragRegionDisablesDoubleClickActionWhenOptedOut() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 140, width: 640, height: 480),
            styleMask: [.titled, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let dragView = PMWindowDragRegionView(allowsDoubleClickAction: false)
        dragView.frame = NSRect(x: 0, y: 0, width: 300, height: 40)
        window.contentView?.addSubview(dragView)

        let before = window.frame
        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 50, y: 20),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 2,
            pressure: 1
        ))
        dragView.mouseDown(with: doubleClick)
        XCTAssertEqual(window.frame, before)
        XCTAssertFalse(window.isMiniaturized)
    }

    // MARK: - WIN-P1-4: Locked resizability, click-through toast & MenuBar toggle

    func testDesktopLyricsLockedRemovesAndRestoresResizableStyleMask() {
        let panel = DesktopLyricsWindowController.makeFloatingPanel(
            initialSize: NSSize(width: 720, height: 180),
            locked: false
        )
        defer { panel.close() }

        XCTAssertTrue(panel.styleMask.contains(.resizable))
        let originalFrame = panel.frame

        DesktopLyricsWindowController.applyLockedResizability(true, to: panel)
        XCTAssertFalse(panel.styleMask.contains(.resizable))
        XCTAssertEqual(panel.frame, originalFrame)

        DesktopLyricsWindowController.applyLockedResizability(false, to: panel)
        XCTAssertTrue(panel.styleMask.contains(.resizable))
        XCTAssertEqual(panel.frame, originalFrame)

        let lockedOnInit = DesktopLyricsWindowController.makeFloatingPanel(
            initialSize: NSSize(width: 720, height: 180),
            locked: true
        )
        defer { lockedOnInit.close() }
        XCTAssertFalse(lockedOnInit.styleMask.contains(.resizable))
    }

    func testEnablingClickThroughShowsUndoableToastAndDisablingDismissesIt() throws {
        let suite = "MacWave2ClickThrough.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            PMToastPresenter.shared.dismiss(key: DesktopLyricsWindowController.clickThroughToastKey)
        }

        PMToastPresenter.shared.dismissAll()
        let controller = DesktopLyricsWindowController(defaults: defaults, restoreOnLaunch: false)
        defer { controller.hide(notifyUser: false) }

        defaults.set(true, forKey: DesktopLyricsInteraction.clickThroughKey)
        controller.refreshInteractionPreferences()

        let presented = try XCTUnwrap(PMToastPresenter.shared.current)
        XCTAssertEqual(presented.item.key, DesktopLyricsWindowController.clickThroughToastKey)
        XCTAssertFalse(presented.item.message.isEmpty)
        let undoAction = try XCTUnwrap(presented.item.action)

        // Performing Undo turns click-through back off.
        undoAction.perform()
        XCTAssertFalse(defaults.bool(forKey: DesktopLyricsInteraction.clickThroughKey))
        controller.refreshInteractionPreferences()
        XCTAssertNil(PMToastPresenter.shared.current)
    }

    // MARK: - WIN-P1-6: Screen clamping and vertical layout clamping

    func testDesktopLyricsClampingKeepsVerticalLayoutAndPartialOffscreenPanelsInsideVisibleFrame() {
        let visibleFrame = NSRect(x: 0, y: 70, width: 1440, height: 805)

        // Panel sitting 24pt above Dock switches from horizontal to vertical without poking below Dock.
        let nearDockHorizontal = NSRect(x: 273, y: 94, width: 893, height: 168)
        let vertical = DesktopLyricsWindowController.layoutFrame(
            current: nearDockHorizontal,
            layout: .vertical,
            visibleFrame: visibleFrame
        )
        XCTAssertNotNil(vertical)
        if let vertical {
            XCTAssertGreaterThanOrEqual(vertical.minY, visibleFrame.minY)
            XCTAssertLessThanOrEqual(vertical.maxY, visibleFrame.maxY)
            XCTAssertGreaterThanOrEqual(vertical.minX, visibleFrame.minX)
            XCTAssertLessThanOrEqual(vertical.maxX, visibleFrame.maxX)
        }

        // Panel intersecting visibleFrame by only 1pt must still be clamped fully inside.
        let barelyIntersecting = NSRect(x: 1439, y: -100, width: 720, height: 180)
        let clamped = DesktopLyricsWindowController.clampedFrame(barelyIntersecting, within: visibleFrame)
        XCTAssertEqual(clamped.maxX, visibleFrame.maxX)
        XCTAssertEqual(clamped.minY, visibleFrame.minY)
        XCTAssertTrue(visibleFrame.contains(clamped))

        // Already contained frame is untouched.
        let inside = NSRect(x: 200, y: 200, width: 720, height: 180)
        XCTAssertEqual(DesktopLyricsWindowController.clampedFrame(inside, within: visibleFrame), inside)
    }

    func testMiniPlayerClampingKeepsFixedSizeFullyInsideVisibleFrame() {
        let visibleFrame = NSRect(x: 0, y: 70, width: 1440, height: 805)
        let offscreen = NSRect(
            x: 2000,
            y: -40,
            width: MiniPlayerWindowController.fixedWidth,
            height: MiniPlayerWindowController.collapsedHeight
        )
        let clamped = MiniPlayerWindowController.clampedFrame(offscreen, within: visibleFrame)
        XCTAssertEqual(clamped.size, offscreen.size)
        XCTAssertEqual(clamped.maxX, visibleFrame.maxX)
        XCTAssertEqual(clamped.minY, visibleFrame.minY)
        XCTAssertTrue(visibleFrame.contains(clamped))

        // Partially offscreen panel (intersecting by 10pt) is pulled fully inside.
        let partial = NSRect(
            x: visibleFrame.maxX - 10,
            y: visibleFrame.maxY - 20,
            width: MiniPlayerWindowController.fixedWidth,
            height: MiniPlayerWindowController.expandedHeight
        )
        let clampedPartial = MiniPlayerWindowController.clampedFrame(partial, within: visibleFrame)
        XCTAssertEqual(clampedPartial.maxX, visibleFrame.maxX)
        XCTAssertEqual(clampedPartial.maxY, visibleFrame.maxY)
        XCTAssertEqual(clampedPartial.size, partial.size)
    }

    // MARK: - WIN-P1-7: Background line observer isolation, cached isDuet & inactive fixedTime

    func testDesktopLyricsBackgroundLineResolutionTracksConcurrentAndBackgroundVoices() {
        let backgroundLine = LyricLine(
            timestamp: 10.5,
            text: "(ooh)",
            endTimestamp: 13.0,
            voice: .primary,
            isBackingVocal: true
        )
        let lead = LyricLine(
            timestamp: 10.0,
            text: "Lead line",
            endTimestamp: 14.0,
            voice: .primary,
            background: [backgroundLine]
        )
        let partner = LyricLine(
            timestamp: 11.0,
            text: "Partner line",
            endTimestamp: 15.0,
            voice: .secondary
        )
        let lyrics = [lead, partner]

        let atStartIndex = LyricPlaybackPositionPolicy.activeLineIndex(in: lyrics, at: 10.1) ?? -1
        XCTAssertEqual(atStartIndex, 0)
        let atStart = DesktopLyricsView.resolveActiveStructuredBackgroundLines(
            in: lyrics,
            currentIndex: atStartIndex,
            at: 10.1
        )
        XCTAssertTrue(atStart.isEmpty)

        let overlapIndex = LyricPlaybackPositionPolicy.activeLineIndex(in: lyrics, at: 11.5) ?? -1
        XCTAssertEqual(overlapIndex, 1)
        let duringOverlap = DesktopLyricsView.resolveActiveStructuredBackgroundLines(
            in: lyrics,
            currentIndex: overlapIndex,
            at: 11.5
        )
        XCTAssertEqual(duringOverlap.map(\.text), ["Lead line", "(ooh)"])

        let afterEndIndex = LyricPlaybackPositionPolicy.activeLineIndex(in: lyrics, at: 16.0) ?? -1
        XCTAssertEqual(afterEndIndex, 1)
        let afterEnd = DesktopLyricsView.resolveActiveStructuredBackgroundLines(
            in: lyrics,
            currentIndex: afterEndIndex,
            at: 16.0
        )
        XCTAssertTrue(afterEnd.isEmpty)
    }

    func testFloatingWordLyricsReprojectFromTheOriginalDocumentAcrossPlaybackModes() throws {
        let full = Song(id: UUID().uuidString, title: "纸港", duration: 180, fileFormat: .flac,
                        filePath: "/songs/paper.flac", sourceID: "test")
        let lines = [
            LyricLine(timestamp: 5, text: "初晴", endTimestamp: 7),
            LyricLine(timestamp: 62, text: "纸帆", syllables: [
                .init(text: "纸", start: 62, end: 62.5), .init(text: "帆", start: 62.5, end: 63)
            ], endTimestamp: 63),
            LyricLine(timestamp: 80, text: "过桥", endTimestamp: 82)
        ]
        let source = MacPlaybackLyricsSource(song: full, lines: lines)
        let player = AppServices.shared.playerService
        player.medleySongIDs.insert(full.id)
        defer { player.medleySongIDs.remove(full.id) }
        var slice = full
        slice.cueStartTime = 60
        slice.cueEndTime = 70
        slice.duration = 10
        let displayed = try XCTUnwrap(source.presenting(for: slice))
        XCTAssertEqual(displayed.map(\.timestamp), [2])
        XCTAssertEqual(displayed.first?.syllables?.map(\.start), [2, 2.5])
        let restored = try XCTUnwrap(source.presenting(for: full))
        XCTAssertEqual(restored.map(\.timestamp), [5, 62, 80])
        XCTAssertEqual(restored.first(where: { $0.id == lines[1].id })?.syllables?.last?.end, 63)
        slice.lyricsFileName = "new.elrc"
        XCTAssertNil(source.presenting(for: slice))
        let next = Song(id: UUID().uuidString, title: "晴川", duration: 180, fileFormat: .flac,
                        filePath: "/songs/bridge.flac", sourceID: "test")
        XCTAssertNil(source.presenting(for: next))
        XCTAssertNil(source.presenting(for: nil))
    }

    func testIslandStateCachesDuetFlagOnLyricsUpdate() {
        let metrics = DesktopLyricsIslandMetrics.resolve(for: DesktopLyricsIslandScreen(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875)
        ))
        let state = DesktopLyricsIslandState(metrics: metrics)
        XCTAssertFalse(state.isDuet)

        let duetLyrics = [
            LyricLine(timestamp: 1, text: "Voice A", endTimestamp: 4, voice: .primary),
            LyricLine(timestamp: 5, text: "Voice B", endTimestamp: 8, voice: .secondary)
        ]
        state.updateLyrics(duetLyrics, songID: "song-duet")
        XCTAssertTrue(state.isDuet)

        let soloLyrics = [
            LyricLine(timestamp: 1, text: "Solo line", endTimestamp: 4)
        ]
        state.updateLyrics(soloLyrics, songID: "song-solo")
        XCTAssertFalse(state.isDuet)
    }

    func testInactiveMiniPlayerWordLineNeverReadsCurrentTime() {
        var reads = 0
        let reader: () -> TimeInterval = {
            reads += 1
            return 42.0
        }

        XCTAssertNil(MacMiniWordLyricLine.resolvedFixedTime(isActive: false, isPlaying: true, currentTime: reader))
        XCTAssertNil(MacMiniWordLyricLine.resolvedFixedTime(isActive: false, isPlaying: false, currentTime: reader))
        XCTAssertNil(MacMiniWordLyricLine.resolvedFixedTime(isActive: true, isPlaying: true, currentTime: reader))
        XCTAssertEqual(reads, 0)

        XCTAssertEqual(MacMiniWordLyricLine.resolvedFixedTime(isActive: true, isPlaying: false, currentTime: reader), 42.0)
        XCTAssertEqual(reads, 1)
    }

    // MARK: - WIN-P1-9: Compact animation occlusion gating & systemMonitor preference gating

    func testIslandCompactAndExpandedRenderingGateOnPresentedExpandedAndOccluded() {
        let metrics = DesktopLyricsIslandMetrics.resolve(for: DesktopLyricsIslandScreen(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875)
        ))
        let state = DesktopLyricsIslandState(metrics: metrics)

        XCTAssertFalse(state.isCompactRenderingActive)
        XCTAssertFalse(state.isExpandedRenderingActive)

        state.presented = true
        XCTAssertTrue(state.isCompactRenderingActive)
        XCTAssertFalse(state.isExpandedRenderingActive)

        state.expanded = true
        XCTAssertFalse(state.isCompactRenderingActive)
        XCTAssertTrue(state.isExpandedRenderingActive)

        state.isOccluded = true
        XCTAssertFalse(state.isCompactRenderingActive)
        XCTAssertFalse(state.isExpandedRenderingActive)

        state.expanded = false
        XCTAssertFalse(state.isCompactRenderingActive)

        state.isOccluded = false
        XCTAssertTrue(state.isCompactRenderingActive)
    }

    func testIslandSystemMonitorPreferenceDefaultsTrueAndStopsWhenDisabled() throws {
        let suite = "MacWave2IslandSysMon.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(DesktopLyricsIslandController.isSystemStatusEnabled(in: defaults))

        defaults.set(false, forKey: DesktopLyricsIslandController.systemStatusKey)
        XCTAssertFalse(DesktopLyricsIslandController.isSystemStatusEnabled(in: defaults))

        let controller = DesktopLyricsIslandController(defaults: defaults)
        controller.state.activity = DesktopLyricsIslandActivity(
            kind: .volume,
            symbol: "speaker.wave.2.fill",
            caption: "Volume",
            title: "",
            level: 0.5,
            trailing: "50%",
            tint: .neutral
        )
        controller.syncSystemMonitor()
        XCTAssertFalse(controller.isSystemMonitorRunning)
        XCTAssertNil(controller.state.activity)
    }

    // MARK: - WIN-P2-1: Detach safety (autosave preservation + exit locked/click-through)

    func testDetachPlaybackBarExitsLockedAndClickThroughAndPreservesSavedAutosaveFrame() throws {
        let suite = "MacWave2Detach.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            PMToastPresenter.shared.dismiss(key: DesktopLyricsWindowController.clickThroughToastKey)
        }

        let autosaveKey = "NSWindow Frame \(DesktopLyricsWindowController.frameAutosaveName)"
        let priorAutosave = UserDefaults.standard.object(forKey: autosaveKey)
        defer {
            if let priorAutosave {
                UserDefaults.standard.set(priorAutosave, forKey: autosaveKey)
            } else {
                UserDefaults.standard.removeObject(forKey: autosaveKey)
            }
        }

        let sentinelAutosave = "111 222 720 180 0 0 1440 900 "
        UserDefaults.standard.set(sentinelAutosave, forKey: autosaveKey)

        defaults.set(true, forKey: DesktopLyricsWindowController.lockedKey)
        defaults.set(true, forKey: DesktopLyricsInteraction.clickThroughKey)

        let controller = DesktopLyricsWindowController(defaults: defaults, restoreOnLaunch: false)
        defer { controller.hide(notifyUser: false) }

        let hostWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 800, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }

        let dropPoint = NSScreen.main.map { NSPoint(x: $0.visibleFrame.midX, y: $0.visibleFrame.midY) }
        controller.detachPlaybackBar(from: hostWindow, at: dropPoint)

        XCTAssertFalse(defaults.bool(forKey: DesktopLyricsWindowController.lockedKey))
        XCTAssertFalse(defaults.bool(forKey: DesktopLyricsInteraction.clickThroughKey))
        if let panel = controller.currentPanel {
            XCTAssertTrue(panel.styleMask.contains(.resizable))
            XCTAssertEqual(panel.frameAutosaveName, "")
        }
        XCTAssertEqual(UserDefaults.standard.string(forKey: autosaveKey), sentinelAutosave)

        controller.reattachPlaybackBar()
        XCTAssertEqual(UserDefaults.standard.string(forKey: autosaveKey), sentinelAutosave)
        if let panel = controller.currentPanel {
            XCTAssertEqual(panel.frameAutosaveName, DesktopLyricsWindowController.frameAutosaveName)
        }
    }

    // MARK: - NP-P1-13: Mini player hides song-specific more menu during live radio

    func testMiniPlayerHidesSongMoreMenuDuringLiveRadio() {
        XCTAssertFalse(MacMiniPlayerView.showsSongMoreMenu(isLiveRadio: true))
        XCTAssertTrue(MacMiniPlayerView.showsSongMoreMenu(isLiveRadio: false))
    }
}
