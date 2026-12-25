import AppKit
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
    var registerCallCount = 0

    func installHandlerIfNeeded() {
        installedHandler = true
    }

    func register(keyCode: UInt32, carbonModifiers: UInt32, identifier: UInt32) -> OSStatus {
        installHandlerIfNeeded()
        registerCallCount += 1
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
    private let ctrlOptP = MacKeyboardShortcut(
        keyCode: 35,
        modifiers: MacKeyboardShortcut.controlModifier | MacKeyboardShortcut.optionModifier,
        keyEquivalent: "p"
    )
    private let ctrlOptN = MacKeyboardShortcut(
        keyCode: 45,
        modifiers: MacKeyboardShortcut.controlModifier | MacKeyboardShortcut.optionModifier,
        keyEquivalent: "n"
    )

    func testDisabledAndUnassignedByDefaultPersistsLocallyInUserDefaults() {
        let suiteName = "primuse.tests.globalHotKeys.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let registrar = FakeGlobalHotKeyRegistrar()
        var triggered: [MacGlobalHotKeyAction] = []
        let controller = MacGlobalHotKeyController(
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            registrar: registrar,
            performAction: { triggered.append($0) },
            cancelInAppRecording: {}
        )

        controller.start()
        XCTAssertFalse(controller.isEnabled)
        XCTAssertTrue(controller.bindings.isEmpty)
        XCTAssertTrue(registrar.registered.isEmpty)

        // Enabling with all actions unassigned registers zero hotkeys until user records one.
        controller.setEnabled(true)
        XCTAssertTrue(registrar.registered.isEmpty)

        // Assigning registers the hotkey and dispatches presses cleanly.
        controller.assign(ctrlOptP, to: .playPause)
        XCTAssertEqual(registrar.registered.count, 1)
        let playID = MacGlobalHotKeyAction.playPause.hotKeyIdentifier
        registrar.simulatePress(identifier: playID)
        XCTAssertEqual(triggered, [.playPause])

        // Device-local UserDefaults restores state into a fresh controller without CloudKVSSync.
        let reloaded = MacGlobalHotKeyController(
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            registrar: FakeGlobalHotKeyRegistrar(),
            performAction: { _ in },
            cancelInAppRecording: {}
        )
        XCTAssertTrue(reloaded.isEnabled)
        XCTAssertEqual(reloaded.bindings, [.playPause: ctrlOptP])

        // Resetting to defaults clears all bindings and unregisters cleanly.
        controller.restoreDefaults()
        XCTAssertTrue(controller.bindings.isEmpty)
        XCTAssertTrue(registrar.registered.isEmpty)

        controller.setEnabled(false)
        controller.stop()
        XCTAssertTrue(registrar.tornDown)
    }

    func testRegistrationFailureIsRecordedInFailedActionsAndClearedAfterRebinding() {
        let suiteName = "primuse.tests.globalHotKeysFailure.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let registrar = FakeGlobalHotKeyRegistrar()
        registrar.failingIdentifiers = [MacGlobalHotKeyAction.nextTrack.hotKeyIdentifier]

        let controller = MacGlobalHotKeyController(
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            registrar: registrar,
            performAction: { _ in },
            cancelInAppRecording: {}
        )
        controller.start()
        controller.setEnabled(true)
        controller.assign(ctrlOptP, to: .nextTrack)

        XCTAssertEqual(controller.failedActions, [.nextTrack])

        registrar.failingIdentifiers.removeAll()
        controller.assign(ctrlOptN, to: .nextTrack)
        XCTAssertTrue(controller.failedActions.isEmpty)
        XCTAssertEqual(
            registrar.registered[MacGlobalHotKeyAction.nextTrack.hotKeyIdentifier]?.keyCode,
            45
        )
    }

    func testGlobalRecordingCancelsAndReRegistersOnResignActiveAndResignKey() {
        let suiteName = "primuse.tests.globalHotKeysResign.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let registrar = FakeGlobalHotKeyRegistrar()
        var triggered: [MacGlobalHotKeyAction] = []
        let controller = MacGlobalHotKeyController(
            defaults: defaults,
            notificationCenter: center,
            registrar: registrar,
            performAction: { triggered.append($0) },
            cancelInAppRecording: {}
        )
        controller.start()
        controller.setEnabled(true)
        controller.assign(ctrlOptP, to: .playPause)
        XCTAssertEqual(registrar.registered.count, 1)

        // Switching apps mid-recording cancels recording and re-registers global hotkeys.
        controller.beginRecording(.playPause)
        XCTAssertEqual(controller.recordingAction, .playPause)
        XCTAssertTrue(controller.isRecordingSuspended)
        XCTAssertTrue(registrar.registered.isEmpty)
        registrar.simulatePress(identifier: MacGlobalHotKeyAction.playPause.hotKeyIdentifier)
        XCTAssertTrue(triggered.isEmpty)

        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        XCTAssertNil(controller.recordingAction)
        XCTAssertFalse(controller.isRecordingSuspended)
        XCTAssertEqual(registrar.registered.count, 1)

        // Switching windows mid-recording also cancels recording and re-registers global hotkeys.
        controller.beginRecording(.nextTrack)
        XCTAssertTrue(registrar.registered.isEmpty)
        center.post(name: NSWindow.didResignKeyNotification, object: nil)
        XCTAssertNil(controller.recordingAction)
        XCTAssertFalse(controller.isRecordingSuspended)
        XCTAssertEqual(registrar.registered.count, 1)
    }

    func testInAppShortcutRecordingSuspendsGlobalHotKeysAndResumesOnFinishOrResign() {
        let suiteName = "primuse.tests.globalHotKeysInApp.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let registrar = FakeGlobalHotKeyRegistrar()
        let store = MacKeyboardShortcutStore.shared
        let previousCallback = store.onRecordingStateChanged
        let previousRecording = store.recordingAction
        XCTAssertNotNil(previousCallback)
        defer {
            store.onRecordingStateChanged = previousCallback
            store.recordingAction = previousRecording
        }

        let controller = MacGlobalHotKeyController(
            defaults: defaults,
            notificationCenter: center,
            registrar: registrar,
            performAction: { _ in },
            cancelInAppRecording: { store.recordingAction = nil }
        )
        store.onRecordingStateChanged = { isRecording in
            controller.setInAppRecordingSuspended(isRecording)
        }

        controller.start()
        controller.setEnabled(true)
        controller.assign(ctrlOptP, to: .playPause)
        XCTAssertEqual(registrar.registered.count, 1)

        // Starting in-app shortcut recording suspends global hotkeys.
        store.recordingAction = .nextTrack
        XCTAssertTrue(controller.isRecordingSuspended)
        XCTAssertTrue(registrar.registered.isEmpty)

        // Finishing in-app shortcut recording resumes global hotkeys.
        store.recordingAction = nil
        XCTAssertFalse(controller.isRecordingSuspended)
        XCTAssertEqual(registrar.registered.count, 1)

        // Resigning active during in-app recording cancels in-app recording and resumes global hotkeys.
        store.recordingAction = .playPause
        XCTAssertTrue(registrar.registered.isEmpty)
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        XCTAssertNil(store.recordingAction)
        XCTAssertFalse(controller.isRecordingSuspended)
        XCTAssertEqual(registrar.registered.count, 1)

        // Switching directly from in-app recording to global recording keeps hotkeys continuously suspended.
        store.recordingAction = .playPause
        let registerCountBeforeSwitch = registrar.registerCallCount
        controller.beginRecording(.playPause)
        XCTAssertNil(store.recordingAction)
        XCTAssertEqual(controller.recordingAction, .playPause)
        XCTAssertTrue(registrar.registered.isEmpty)
        XCTAssertEqual(registrar.registerCallCount, registerCountBeforeSwitch)

        // Switching directly from global recording back to in-app recording clears global recording
        // without briefly re-registering hotkeys.
        let registerCountBeforeReverseSwitch = registrar.registerCallCount
        store.recordingAction = .toggleMute
        XCTAssertNil(controller.recordingAction)
        XCTAssertTrue(controller.isRecordingSuspended)
        XCTAssertTrue(registrar.registered.isEmpty)
        XCTAssertEqual(registrar.registerCallCount, registerCountBeforeReverseSwitch)

        // Resigning key clears in-app recording and resumes global hotkeys.
        center.post(name: NSWindow.didResignKeyNotification, object: nil)
        XCTAssertNil(store.recordingAction)
        XCTAssertNil(controller.recordingAction)
        XCTAssertFalse(controller.isRecordingSuspended)
        XCTAssertEqual(registrar.registered.count, 1)
    }

    /// 全局快捷键自己管开、关:`startUntilTermination` 注册上,App 退出(`willTerminate`)时自己撤掉,重复调用只挂一次。
    func testStartUntilTerminationRegistersAndTearsDownWhenTheAppTerminates() {
        let suiteName = "primuse.tests.globalHotKeysLifecycle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let registrar = FakeGlobalHotKeyRegistrar()
        let controller = MacGlobalHotKeyController(
            defaults: defaults,
            notificationCenter: center,
            registrar: registrar,
            performAction: { _ in },
            cancelInAppRecording: {}
        )
        controller.setEnabled(true)
        controller.assign(ctrlOptP, to: .playPause)
        // 还没开始:绑了也不注册。
        XCTAssertTrue(registrar.registered.isEmpty)

        controller.startUntilTermination()
        controller.startUntilTermination()
        XCTAssertEqual(registrar.registered.count, 1)
        XCTAssertFalse(registrar.tornDown)

        center.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertTrue(registrar.tornDown)
        XCTAssertTrue(registrar.registered.isEmpty)
    }

    /// 应用内或全局快捷键有一个在录制,按键监听和菜单快捷键就不拿按键当快捷键用(`isRecordingShortcut`)。
    /// 共用的那一份接的是共用的全局快捷键。
    func testShortcutStoreReportsRecordingFromEitherRecorder() {
        let suiteName = "primuse.tests.globalHotKeysRecordingFlag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = MacGlobalHotKeyController(
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            registrar: FakeGlobalHotKeyRegistrar(),
            performAction: { _ in },
            cancelInAppRecording: {}
        )
        let store = MacKeyboardShortcutStore(
            defaults: defaults,
            observesWindowContext: false,
            acceptsWindow: { _ in true },
            isRecordingGlobalHotKey: { controller.recordingAction != nil }
        )
        XCTAssertFalse(store.isRecordingShortcut)

        store.recordingAction = .playPause
        XCTAssertTrue(store.isRecordingShortcut)
        store.recordingAction = nil
        XCTAssertFalse(store.isRecordingShortcut)

        controller.beginRecording(.nextTrack)
        XCTAssertTrue(store.isRecordingShortcut)
        XCTAssertTrue(store.suspendsMenuKeyEquivalents)
        XCTAssertNil(store.menuKeyboardShortcut(for: .openMainWindow))
        controller.cancelRecording()
        XCTAssertFalse(store.isRecordingShortcut)
        XCTAssertFalse(store.suspendsMenuKeyEquivalents)
        XCTAssertNotNil(store.menuKeyboardShortcut(for: .openMainWindow))

        let shared = MacKeyboardShortcutStore.shared
        XCTAssertEqual(
            shared.isRecordingShortcut,
            shared.recordingAction != nil || MacGlobalHotKeyController.shared.recordingAction != nil
        )
        // 不带全局快捷键的那份只看自己。
        let standalone = MacKeyboardShortcutStore(
            defaults: defaults,
            observesWindowContext: false,
            acceptsWindow: { _ in true }
        )
        controller.beginRecording(.playPause)
        XCTAssertFalse(standalone.isRecordingShortcut)
        controller.cancelRecording()
    }

    func testEveryGlobalActionDelegatesTitleToSharedInAppAction() {
        for action in MacGlobalHotKeyAction.allCases {
            XCTAssertFalse(action.localizedTitle.isEmpty)
            XCTAssertEqual(action.localizedTitle, action.keyboardShortcutAction.localizedTitle)
        }
    }

    func testMatchingInAppActionFlagsGlobalBindingEqualToInAppShortcut() {
        let suiteName = "primuse.tests.globalHotKeysConflictFlag.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = MacGlobalHotKeyController(
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            registrar: FakeGlobalHotKeyRegistrar(),
            performAction: { _ in },
            cancelInAppRecording: {}
        )
        let inAppShortcuts = MacKeyboardShortcutPolicy.defaults
        controller.assign(MacKeyboardShortcutAction.nextTrack.defaultShortcut, to: .playPause)
        controller.assign(ctrlOptP, to: .nextTrack)

        XCTAssertEqual(
            controller.matchingInAppAction(for: .playPause, in: inAppShortcuts),
            .nextTrack
        )
        XCTAssertNil(controller.matchingInAppAction(for: .nextTrack, in: inAppShortcuts))
    }
}
