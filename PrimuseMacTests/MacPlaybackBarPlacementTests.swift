import AppKit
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
}
