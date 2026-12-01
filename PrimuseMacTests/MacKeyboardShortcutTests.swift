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

    func testStoreMenuShortcutsReflectCustomizationAndSuspendDuringRecordingOrTextEditing() {
        let suiteName = "primuse.tests.macShortcuts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MacKeyboardShortcutStore(
            defaults: defaults,
            syncsWithCloud: false,
            observesTextEditing: false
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

        // Assigning a custom shortcut updates both persistence and menu bar projection.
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

        // Menu equivalents suspend while recording or editing text so keystrokes are never hijacked.
        store.recordingAction = .nextTrack
        XCTAssertNil(store.menuKeyboardShortcut(for: .nextTrack))
        store.recordingAction = nil
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .nextTrack))

        store.isEditingText = true
        XCTAssertNil(store.menuKeyboardShortcut(for: .nextTrack))
        store.isEditingText = false
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .nextTrack))

        // Reloading from UserDefaults picks up external (e.g. CloudKVSSync) writes.
        let externalStore = MacKeyboardShortcutStore(
            defaults: defaults,
            syncsWithCloud: false,
            observesTextEditing: false
        )
        XCTAssertEqual(externalStore.shortcut(for: .playPause), customPlayPause)
        externalStore.remove(.toggleMute)
        store.reloadFromDefaults()
        XCTAssertNil(store.shortcut(for: .toggleMute))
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
}
