import AppKit
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacPlaybackBarPlacementTests: XCTestCase {
    func testGlassBarRoundsOnlyTheTopCornersWhileDocked() {
        let rect = CGRect(x: 0, y: 0, width: 240, height: PMSize.bottomBar)
        let docked = MacBottomBar.backgroundShape(isFloating: false, appearance: .glass).path(in: rect)
        let floating = MacBottomBar.backgroundShape(isFloating: true, appearance: .glass).path(in: rect)
        for x in [rect.minX + 1, rect.maxX - 1] {
            XCTAssertFalse(docked.contains(CGPoint(x: x, y: rect.minY + 1)))
            XCTAssertTrue(docked.contains(CGPoint(x: x, y: rect.maxY - 1)))
            XCTAssertFalse(floating.contains(CGPoint(x: x, y: rect.minY + 1)))
            XCTAssertFalse(floating.contains(CGPoint(x: x, y: rect.maxY - 1)))
        }
    }

    func testDropSnapsToWindowBottomAndDetachesOnlyOnAVisibleDisplay() {
        let window = CGRect(x: -1_000, y: 80, width: 840, height: 600)
        let screen = CGRect(x: -1_680, y: 30, width: 1_680, height: 950)
        let start = CGPoint(x: window.midX, y: window.minY + PMSize.bottomBar)
        func drop(_ x: CGFloat, _ y: CGFloat, from mode: MacPlaybackBarMode = .docked) -> MacPlaybackBarDrop.Preview {
            MacPlaybackBarDrop.preview(
                at: CGPoint(x: x, y: y), from: start, mode: mode, window: window, screens: [screen]
            )
        }

        XCTAssertEqual(drop(start.x, start.y + 10).mode, .docked)
        XCTAssertEqual(drop(start.x, start.y + 100), .init(mode: .floating, bottomInset: 100))
        XCTAssertEqual(drop(start.x + 80, start.y, from: .floating).mode, .floating)
        XCTAssertEqual(drop(start.x, start.y - 8, from: .floating).mode, .docked)
        XCTAssertEqual(drop(window.minX - 10, start.y).mode, .docked)
        XCTAssertEqual(drop(window.minX - 30, start.y).mode, .desktopLyrics)
        XCTAssertNotEqual(drop(screen.minX - 5, start.y).mode, .desktopLyrics)
        XCTAssertTrue(MacPlaybackBarDrop.canReattach(at: CGPoint(x: start.x, y: window.minY + 15), in: window))
        XCTAssertFalse(MacPlaybackBarDrop.canReattach(at: CGPoint(x: start.x, y: window.midY), in: window))
        XCTAssertFalse(MacPlaybackBarDrop.canReattach(at: CGPoint(x: start.x, y: window.minY - 1), in: window))
    }

    func testDesktopPreviewFitsTheDropDisplay() {
        let screen = CGRect(x: -1_200, y: 28, width: 1_200, height: 800)
        let frame = MacPlaybackBarDrop.screenFrame(
            size: CGSize(width: 1_500, height: 90),
            at: CGPoint(x: screen.minX + 5, y: screen.minY + 5),
            in: screen
        )
        XCTAssertEqual(frame, CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: 90))
    }

    func testAppKitHandlePreviewsThenCommitsOnMouseUp() throws {
        let placement = MacPlaybackBarPlacement.shared
        placement.set(.docked)
        defer { placement.set(.docked) }
        let window = NSWindow(
            contentRect: NSRect(x: 180, y: 160, width: 840, height: 560),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let handle = MacPlaybackBarDragHandleView(frame: NSRect(x: 395, y: 63, width: 48, height: 12))
        let content = try XCTUnwrap(window.contentView)
        content.addSubview(handle)
        var preview: MacPlaybackBarDrop.Preview?
        handle.onPreview = { preview = $0 }

        func event(_ type: NSEvent.EventType, y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: 420, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }

        handle.mouseDown(with: try event(.leftMouseDown, y: 69))
        handle.mouseDragged(with: try event(.leftMouseDragged, y: 110))
        XCTAssertEqual(preview?.mode, .floating)
        XCTAssertEqual(placement.mode, .docked)
        handle.mouseUp(with: try event(.leftMouseUp, y: 110))
        XCTAssertNil(preview)
        XCTAssertEqual(placement.mode, .floating)

        handle.mouseDown(with: try event(.leftMouseDown, y: 79))
        handle.mouseDragged(with: try event(.leftMouseDragged, y: 71))
        XCTAssertEqual(preview?.mode, .docked)
        handle.mouseUp(with: try event(.leftMouseUp, y: 71))
        XCTAssertEqual(placement.mode, .docked)

        placement.set(.hidden)
        XCTAssertFalse(placement.mode.isInWindow)
        placement.set(.docked)
        XCTAssertTrue(placement.mode.isInWindow)
    }

    func testHandleForwardsPlaybackShortcutsAndCancelsOnlyAnActiveDrag() throws {
        final class KeyReceiver: NSResponder {
            var keys: [UInt16] = []
            override func keyDown(with event: NSEvent) { keys.append(event.keyCode) }
        }

        let placement = MacPlaybackBarPlacement.shared
        let originalMode = placement.mode
        let window = NSWindow(
            contentRect: NSRect(x: 180, y: 160, width: 840, height: 560),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let handle = MacPlaybackBarDragHandleView(frame: NSRect(x: 395, y: 63, width: 48, height: 12))
        try XCTUnwrap(window.contentView).addSubview(handle)
        let receiver = KeyReceiver()
        handle.nextResponder = receiver
        defer { handle.nextResponder = nil }
        XCTAssertEqual(handle.accessibilityRole(), .button)

        func key(_ code: UInt16, _ text: String, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
            ))
        }
        func mouse(_ type: NSEvent.EventType, y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 420, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }

        let space = try key(49, " ")
        let enter = try key(36, "\r")
        let escape = try key(53, "\u{1b}")
        for event in [space, enter, escape] {
            XCTAssertFalse(handle.handlesDragCancellation(event))
            handle.keyDown(with: event)
        }
        XCTAssertEqual(receiver.keys, [49, 36, 53])
        var preview: MacPlaybackBarDrop.Preview?
        handle.onPreview = { preview = $0 }
        handle.mouseDown(with: try mouse(.leftMouseDown, y: 69))
        handle.mouseDragged(with: try mouse(.leftMouseDragged, y: 110))
        XCTAssertNotNil(preview)
        XCTAssertFalse(handle.handlesDragCancellation(space))
        XCTAssertFalse(handle.handlesDragCancellation(enter))
        XCTAssertFalse(handle.handlesDragCancellation(try key(53, "\u{1b}", modifiers: .command)))
        XCTAssertTrue(handle.handlesDragCancellation(escape))
        handle.keyDown(with: escape)
        XCTAssertNil(preview)
        XCTAssertFalse(handle.handlesDragCancellation(escape))
        handle.mouseUp(with: try mouse(.leftMouseUp, y: 110))
        XCTAssertEqual(placement.mode, originalMode)
        XCTAssertEqual(receiver.keys, [49, 36, 53])
    }

    func testNowPlayingControlsVisibilityFollowsPlaybackBarMode() {
        let docked = MacNowPlayingControlsPolicy.visibility(
            isWindowFullScreen: false,
            isPlaybackBarInWindow: MacPlaybackBarMode.docked.isInWindow,
            isLiveRadio: false,
            showsVolumeBarPreference: true,
            isCasting: false
        )
        XCTAssertFalse(docked.showsCoverTransport)
        XCTAssertFalse(docked.showsFloatingQueue)
        XCTAssertFalse(docked.showsFloatingFullScreenEntry)
        XCTAssertFalse(docked.showsVolumePill)

        for detachedMode in [MacPlaybackBarMode.desktopLyrics, .hidden] {
            let detached = MacNowPlayingControlsPolicy.visibility(
                isWindowFullScreen: false,
                isPlaybackBarInWindow: detachedMode.isInWindow,
                isLiveRadio: false,
                showsVolumeBarPreference: true,
                isCasting: false
            )
            XCTAssertTrue(detached.showsCoverTransport)
            XCTAssertTrue(detached.showsFloatingQueue)
            XCTAssertTrue(detached.showsFloatingFullScreenEntry)
            XCTAssertTrue(detached.showsVolumePill)
            XCTAssertFalse(detached.showsFloatingSearch)
        }
    }

    func testPlacementPersistsInWindowAndHiddenModesButNeverTransientDetach() throws {
        let suite = "MacPlaybackBarPlacementTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(MacPlaybackBarPlacement.persistedMode(in: defaults), .docked)

        let placement = MacPlaybackBarPlacement(defaults: defaults)
        XCTAssertEqual(placement.mode, .docked)

        placement.set(.floating)
        XCTAssertEqual(MacPlaybackBarPlacement.persistedMode(in: defaults), .floating)
        XCTAssertEqual(MacPlaybackBarPlacement(defaults: defaults).mode, .floating)

        placement.set(.hidden)
        XCTAssertEqual(MacPlaybackBarPlacement.persistedMode(in: defaults), .hidden)
        XCTAssertEqual(MacPlaybackBarPlacement(defaults: defaults).mode, .hidden)

        placement.set(.docked)
        XCTAssertEqual(MacPlaybackBarPlacement.persistedMode(in: defaults), .docked)
        XCTAssertEqual(MacPlaybackBarPlacement(defaults: defaults).mode, .docked)

        // Detaching into desktop lyrics must not overwrite persisted in-window preference.
        placement.set(.floating)
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 800, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }

        let controller = DesktopLyricsWindowController(defaults: defaults, restoreOnLaunch: false)
        defer { controller.hide(notifyUser: false) }

        placement.set(.desktopLyrics, from: hostWindow, at: nil, desktopLyricsController: controller)
        XCTAssertEqual(placement.mode, .desktopLyrics)
        XCTAssertEqual(MacPlaybackBarPlacement.persistedMode(in: defaults), .floating)
        XCTAssertEqual(MacPlaybackBarPlacement(defaults: defaults).mode, .floating)

        // Closing detached desktop lyrics restores the prior in-window mode (.floating).
        placement.desktopLyricsDidClose()
        XCTAssertEqual(placement.mode, .floating)
        XCTAssertEqual(MacPlaybackBarPlacement.persistedMode(in: defaults), .floating)

        // Corrupt or manually written transient rawValue safely falls back to .docked.
        defaults.set(MacPlaybackBarMode.desktopLyrics.rawValue, forKey: MacPlaybackBarPlacement.modeKey)
        XCTAssertEqual(MacPlaybackBarPlacement.persistedMode(in: defaults), .docked)
        XCTAssertEqual(MacPlaybackBarPlacement(defaults: defaults).mode, .docked)
    }

    /// 从哪里藏起播放栏都一样：重启以后再叫出来，还是藏之前的浮动，不是默认的停靠。
    func testABarHiddenWhileFloatingComesBackFloatingAfterARelaunch() throws {
        let suite = "MacPlaybackBarPlacementTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let placement = MacPlaybackBarPlacement(defaults: defaults)
        placement.set(.floating)
        placement.set(.hidden)

        let relaunched = MacPlaybackBarPlacement(defaults: defaults)
        XCTAssertEqual(relaunched.mode, .hidden)
        MacPlaybackBarMenuController.toggleVisibility(currentMode: relaunched.mode, defaults: defaults) { relaunched.set($0) }
        XCTAssertEqual(relaunched.mode, .floating)
    }
}

@MainActor
final class MacHomeLegacySectionListTests: XCTestCase {
    func testLegacySectionListIsolatesSectionHostsAndPreservesExactMetrics() async throws {
        for width: CGFloat in [640, 1280] {
            let probe = LegacyHomeScrollProbe()
            probe.hiddenSections = [1, 4, 7]
            let window = makeWindow(probe: probe, sectionCount: 10, width: width)
            defer { window.contentView = nil; window.close() }
            try await settle(window)

            let scroll = try XCTUnwrap(findOuterScrollView(in: window.contentView!))
            let table = try XCTUnwrap(scroll.documentView as? NSTableView)
            XCTAssertEqual(table.style, .fullWidth)
            XCTAssertEqual(table.intercellSpacing, .zero)
            XCTAssertEqual(table.selectionHighlightStyle, .none)
            XCTAssertFalse(scroll.hasVerticalScroller)
            XCTAssertTrue(probe.active.contains(0))
            XCTAssertEqual(probe.tracksArtworkScrollVisibility, false)

            // Each realized section must sit in its own cell NSHostingView inside NSTableView,
            // rather than sharing one root NSHostingView inside ScrollView.
            let cellHosts = collectHostingViews(in: table)
            XCTAssertGreaterThanOrEqual(cellHosts.count, 2, "Each section row must have its own cell NSHostingView")

            // Scroll to the bottom so all 7 visible sections have mounted once.
            for _ in 0..<4 {
                scroll.contentView.scroll(to: CGPoint(x: 0, y: max(0, table.frame.height - scroll.contentSize.height)))
                scroll.reflectScrolledClipView(scroll.contentView)
                try await settle(window)
            }
            XCTAssertTrue(probe.active.contains(9), "The last section must be reachable")
            XCTAssertEqual(table.frame.height, 7 * 300 + 6 * PMSpace.xxl + PMSpace.l24 + 104, accuracy: 2,
                           "Hidden sections must not leave extra row spacing")

            // Once mounted, scrolling back to the top and down again must translate NSClipView
            // without re-evaluating section bodies.
            let evaluationsAfterWarmup = probe.evaluations
            for y in stride(from: max(0, table.frame.height - scroll.contentSize.height), through: 0, by: -180) {
                scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                window.contentView?.layoutSubtreeIfNeeded()
            }
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(window)
            XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 1)
            XCTAssertEqual(probe.evaluations, evaluationsAfterWarmup,
                           "Scrolling across mounted NSTableView section cells must not re-evaluate SwiftUI section bodies")
        }
    }

    func testLegacySectionListDefersAndRecyclesDistantOffscreenRows() async throws {
        let probe = LegacyHomeScrollProbe()
        let window = makeWindow(probe: probe, sectionCount: 40, width: 800)
        defer { window.contentView = nil; window.close() }
        try await settle(window)

        let scroll = try XCTUnwrap(findOuterScrollView(in: window.contentView!))
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        XCTAssertTrue(probe.active.contains(0))
        XCTAssertFalse(probe.evaluations.keys.contains(39), "Distant offscreen section must not build on appear")

        for _ in 0..<6 {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: max(0, table.frame.height - scroll.contentSize.height)))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(window)
        }
        XCTAssertTrue(probe.active.contains(39), "Bottom section must mount when scrolled to bottom")
    }

    func testNestedHorizontalScrollAttachesDragGestureOnlyToInnerScrollView() async throws {
        _ = NSApplication.shared
        let baselineWindow = makeWindow(probe: LegacyHomeScrollProbe(), sectionCount: 2, width: 800)
        defer { baselineWindow.contentView = nil; baselineWindow.close() }
        try await settle(baselineWindow)
        let baselineOuter = try XCTUnwrap(findOuterScrollView(in: baselineWindow.contentView!))
        let baselineOuterPanCount = baselineOuter.gestureRecognizers.filter { $0 is NSPanGestureRecognizer }.count

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 520),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }

        let host = NSHostingView(rootView: MacHomeDashboardScroll(usesSectionList: true) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Artists")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(0..<12, id: \.self) { index in
                            RoundedRectangle(cornerRadius: 8).frame(width: 120, height: 110).id(index)
                        }
                    }
                }
                .pmForceHideScrollers()
                .pmEnableHorizontalDragScroll()
            }
        })
        host.sizingOptions = []
        host.frame = window.contentLayoutRect
        window.contentView = host
        window.orderFront(nil)
        try await settle(window)
        try await settle(window)

        let allScrollViews = collectScrollViews(in: host)
        let outer = try XCTUnwrap(allScrollViews.first { $0.documentView is NSTableView })
        let inner = try XCTUnwrap(allScrollViews.first { $0 !== outer })
        let outerPanCount = outer.gestureRecognizers.filter { $0 is NSPanGestureRecognizer }.count
        XCTAssertEqual(outerPanCount, baselineOuterPanCount,
                       "pmEnableHorizontalDragScroll must not add a pan recognizer to the outer vertical scroll view")
        XCTAssertTrue(inner.gestureRecognizers.contains { ($0 as? NSPanGestureRecognizer)?.buttonMask == 0x1 },
                      "Inner horizontal scroll view must receive the left-mouse pan recognizer")
        XCTAssertGreaterThanOrEqual(inner.frame.height, 108, "Horizontal scroll view inside List row must retain content height")
    }

    private func makeWindow(probe: LegacyHomeScrollProbe, sectionCount: Int, width: CGFloat) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 520),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: MacHomeDashboardScroll(usesSectionList: true) {
            if probe.hasContent {
                ForEach(0..<sectionCount, id: \.self) { index in
                    if !probe.hiddenSections.contains(index) {
                        LegacyHomeScrollProbeSection(index: index, probe: probe)
                    }
                }
            }
        })
        host.sizingOptions = []
        host.frame = window.contentLayoutRect
        window.contentView = host
        window.orderFront(nil)
        return window
    }

    private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func findOuterScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.findOuterScrollView(in: $0) }.first
    }

    private func collectScrollViews(in view: NSView) -> [NSScrollView] {
        var result: [NSScrollView] = []
        if let sv = view as? NSScrollView { result.append(sv) }
        for sub in view.subviews { result.append(contentsOf: collectScrollViews(in: sub)) }
        return result
    }

    private func collectHostingViews(in view: NSView) -> [NSView] {
        var result: [NSView] = []
        if String(reflecting: type(of: view)).contains("Hosting") { result.append(view) }
        for sub in view.subviews { result.append(contentsOf: collectHostingViews(in: sub)) }
        return result
    }

    @MainActor
    func testMacPersistedRouteCodecStartsDirectlyAtNonHomeRouteWithoutFlashingHome() throws {
        let suite = "mac-route-codec-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(MacPersistedRouteCodec.initialStaticRoute(defaults: defaults), .home)

        defaults.set(MacPersistedRouteCodec.persistenceID(for: .section(.songs)), forKey: MacPersistedRouteCodec.persistedRouteKey)
        let initialSongs = MacPersistedRouteCodec.initialStaticRoute(defaults: defaults)
        XCTAssertEqual(initialSongs, .section(.songs))
        let routeSwitch = MacRouteSwitch(initial: initialSongs)
        XCTAssertEqual(routeSwitch.shown, .section(.songs))
        XCTAssertEqual(routeSwitch.requested, .section(.songs))
        XCTAssertTrue(routeSwitch.rowHighlight(for: .section(.songs)).isSelected)
        XCTAssertFalse(routeSwitch.rowHighlight(for: .home).isSelected)

        defaults.set("playlist:custom-123", forKey: MacPersistedRouteCodec.persistedRouteKey)
        XCTAssertEqual(MacPersistedRouteCodec.initialStaticRoute(defaults: defaults), .section(.playlists))

        defaults.set("section:statistics", forKey: MacPersistedRouteCodec.persistedRouteKey)
        XCTAssertEqual(MacPersistedRouteCodec.initialStaticRoute(defaults: defaults), .home)
    }
}

@MainActor @Observable
private final class LegacyHomeScrollProbe {
    var hasContent = true
    var hiddenSections: Set<Int> = []
    @ObservationIgnored var evaluations: [Int: Int] = [:]
    @ObservationIgnored var active: Set<Int> = []
    @ObservationIgnored var tracksArtworkScrollVisibility: Bool?
}

private struct LegacyHomeScrollProbeSection: View {
    let index: Int
    let probe: LegacyHomeScrollProbe
    @Environment(\.tracksArtworkScrollVisibility) private var tracksArtworkScrollVisibility

    var body: some View {
        let _ = {
            probe.evaluations[index, default: 0] += 1
            probe.tracksArtworkScrollVisibility = tracksArtworkScrollVisibility
        }()
        Text("Legacy Section \(index)")
            .frame(maxWidth: .infinity)
            .frame(height: 300)
            .onAppear { probe.active.insert(index) }
            .onDisappear { probe.active.remove(index) }
    }
}
