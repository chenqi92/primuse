import Carbon.HIToolbox
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
private final class FakeGlobalHotKeyRegistrar: MacGlobalHotKeyRegistrar {
    struct Entry: Equatable {
        let keyCode: UInt32
        let carbonModifiers: UInt32
        let identifier: UInt32
    }

    var onHotKeyPressed: (@MainActor (UInt32) -> Void)?
    var installedHandler = false
    var tornDown = false
    var registered: [UInt32: Entry] = [:]
    var failingIdentifiers: Set<UInt32> = []

    func installHandlerIfNeeded() {
        installedHandler = true
    }

    func register(keyCode: UInt32, carbonModifiers: UInt32, identifier: UInt32) -> OSStatus {
        installHandlerIfNeeded()
        if failingIdentifiers.contains(identifier) {
            return OSStatus(eventHotKeyExistsErr)
        }
        registered[identifier] = Entry(
            keyCode: keyCode,
            carbonModifiers: carbonModifiers,
            identifier: identifier
        )
        return noErr
    }

    func unregisterAll() {
        registered.removeAll()
    }

    func tearDown() {
        unregisterAll()
        tornDown = true
    }

    func simulatePress(identifier: UInt32) {
        onHotKeyPressed?(identifier)
    }
}

@MainActor
final class MacGlobalHotKeyTests: XCTestCase {
    func testDisabledByDefaultRegistersZeroHotKeysUntilEnabled() {
        let suiteName = "primuse.tests.globalHotKeys.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let registrar = FakeGlobalHotKeyRegistrar()
        var triggered: [MacGlobalHotKeyAction] = []
        let controller = MacGlobalHotKeyController(
            defaults: defaults,
            syncsWithCloud: false,
            registrar: registrar,
            performAction: { triggered.append($0) }
        )

        controller.start()
        XCTAssertFalse(controller.isEnabled)
        XCTAssertTrue(registrar.registered.isEmpty)

        // Enabling registers all default bindings and dispatches presses cleanly.
        controller.setEnabled(true)
        XCTAssertEqual(registrar.registered.count, MacGlobalHotKeyPolicy.defaultBindings.count)
        let playID = MacGlobalHotKeyAction.playPause.hotKeyIdentifier
        registrar.simulatePress(identifier: playID)
        XCTAssertEqual(triggered, [.playPause])

        // Entering recording mode suspends Carbon registrations so existing combos can be re-recorded.
        controller.recordingAction = .playPause
        XCTAssertTrue(registrar.registered.isEmpty)
        registrar.simulatePress(identifier: playID)
        XCTAssertEqual(triggered, [.playPause])

        controller.recordingAction = nil
        XCTAssertEqual(registrar.registered.count, MacGlobalHotKeyPolicy.defaultBindings.count)

        // Disabling unregisters everything cleanly.
        controller.setEnabled(false)
        XCTAssertTrue(registrar.registered.isEmpty)

        controller.stop()
        XCTAssertTrue(registrar.tornDown)
    }

    func testConflictErrorIsRecordedInFailedActionsAndClearedAfterRebinding() {
        let suiteName = "primuse.tests.globalHotKeysConflict.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let registrar = FakeGlobalHotKeyRegistrar()
        registrar.failingIdentifiers = [MacGlobalHotKeyAction.nextTrack.hotKeyIdentifier]

        let controller = MacGlobalHotKeyController(
            defaults: defaults,
            syncsWithCloud: false,
            registrar: registrar,
            performAction: { _ in }
        )
        controller.start()
        controller.setEnabled(true)

        XCTAssertEqual(controller.failedActions, [.nextTrack])

        registrar.failingIdentifiers.removeAll()
        let custom = MacKeyboardShortcut(
            keyCode: 45,
            modifiers: MacKeyboardShortcut.controlModifier | MacKeyboardShortcut.optionModifier,
            keyEquivalent: "n"
        )
        controller.assign(custom, to: .nextTrack)
        XCTAssertTrue(controller.failedActions.isEmpty)
        XCTAssertEqual(
            registrar.registered[MacGlobalHotKeyAction.nextTrack.hotKeyIdentifier]?.keyCode,
            45
        )
    }
}
