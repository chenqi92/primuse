import AppKit
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class MacTrackpadGestureTests: XCTestCase {
    func testSwipeNavigationRegistryPrioritizesOverlayOverDetailAndIsolatesWindows() {
        let registry = MacSwipeNavigationRegistry.shared
        let windowA = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let windowB = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        windowA.isReleasedWhenClosed = false
        windowB.isReleasedWhenClosed = false

        let detailToken1 = UUID()
        let detailToken2 = UUID()
        let overlayToken = UUID()
        let otherWindowToken = UUID()
        defer {
            registry.unregisterBack(token: detailToken1, from: windowA)
            registry.unregisterBack(token: detailToken2, from: windowA)
            registry.unregisterBack(token: overlayToken, from: windowA)
            registry.unregisterBack(token: otherWindowToken, from: windowB)
        }

        var log: [String] = []
        registry.registerBack(token: detailToken1, for: windowA, priority: .detail) {
            log.append("album")
            registry.unregisterBack(token: detailToken1, from: windowA)
        }
        registry.registerBack(token: detailToken2, for: windowA, priority: .detail) {
            log.append("artist")
            registry.unregisterBack(token: detailToken2, from: windowA)
        }
        registry.registerBack(token: overlayToken, for: windowA, priority: .overlay) {
            log.append("nowPlaying")
            registry.unregisterBack(token: overlayToken, from: windowA)
        }
        registry.registerBack(token: otherWindowToken, for: windowB, priority: .detail) {
            log.append("windowB")
        }

        // First swipe dismisses the overlay, then pops innermost detail, then outer detail.
        XCTAssertTrue(registry.performBack(in: windowA))
        XCTAssertTrue(registry.performBack(in: windowA))
        XCTAssertTrue(registry.performBack(in: windowA))
        XCTAssertFalse(registry.performBack(in: windowA))
        XCTAssertEqual(log, ["nowPlaying", "artist", "album"])

        // Window B remains completely unaffected by window A's swipes.
        XCTAssertTrue(registry.canGoBack(in: windowB))
        XCTAssertTrue(registry.performBack(in: windowB))
        XCTAssertEqual(log, ["nowPlaying", "artist", "album", "windowB"])
    }

    func testVolumeSliderScrollWheelAdjustsOnlyWhenEnabled() {
        var committedValue = 0.5
        var editingStates: [Bool] = []
        let slider = PMWindowSafeSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
        let coordinator = PMVolumeSlider.Coordinator(value: .init(
            get: { committedValue },
            set: { committedValue = $0 }
        ))
        slider.target = coordinator
        slider.action = #selector(PMVolumeSlider.Coordinator.valueChanged(_:))
        slider.onEditingChanged = { editingStates.append($0) }

        XCTAssertTrue(slider.applyScrollWheelDelta(
            deltaX: 0,
            deltaY: 1,
            hasPreciseDeltas: false,
            isDirectionInverted: false,
            endsEditing: true
        ))
        XCTAssertEqual(slider.doubleValue, 0.55, accuracy: 0.001)
        XCTAssertEqual(committedValue, 0.55, accuracy: 0.001)
        XCTAssertEqual(editingStates, [false])

        slider.isEnabled = false
        XCTAssertFalse(slider.applyScrollWheelDelta(
            deltaX: 0,
            deltaY: -1,
            hasPreciseDeltas: false,
            isDirectionInverted: false,
            endsEditing: true
        ))
        XCTAssertEqual(committedValue, 0.55, accuracy: 0.001)
    }
}
