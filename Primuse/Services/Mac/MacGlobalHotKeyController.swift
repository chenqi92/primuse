#if os(macOS)
import AppKit
import Carbon.HIToolbox
import Foundation
import Observation
import PrimuseKit

@MainActor
protocol MacGlobalHotKeyRegistrar: AnyObject {
    var onHotKeyPressed: (@MainActor (UInt32) -> Void)? { get set }
    func installHandlerIfNeeded()
    func register(keyCode: UInt32, carbonModifiers: UInt32, identifier: UInt32) -> OSStatus
    func unregisterAll()
    func tearDown()
}

/// App Store sandbox-compliant system-wide hotkey registrar backed by Carbon `RegisterEventHotKey`.
/// Requires zero Accessibility or Input Monitoring permissions.
@MainActor
final class CarbonGlobalHotKeyRegistrar: MacGlobalHotKeyRegistrar {
    var onHotKeyPressed: (@MainActor (UInt32) -> Void)?
    nonisolated(unsafe) private var eventHandlerRef: EventHandlerRef?
    nonisolated(unsafe) private var registeredHotKeys: [UInt32: EventHotKeyRef] = [:]

    deinit {
        for ref in registeredHotKeys.values {
            UnregisterEventHotKey(ref)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handler: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let readStatus = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard readStatus == noErr,
                      hotKeyID.signature == MacGlobalHotKeyPolicy.hotKeySignature else {
                    return OSStatus(eventNotHandledErr)
                }
                let registrar = Unmanaged<CarbonGlobalHotKeyRegistrar>.fromOpaque(userData)
                    .takeUnretainedValue()
                let identifier = hotKeyID.id
                MainActor.assumeIsolated {
                    registrar.onHotKeyPressed?(identifier)
                }
                return noErr
            },
            1,
            &eventType,
            userData,
            &handler
        )
        if status == noErr {
            eventHandlerRef = handler
        }
    }

    func register(keyCode: UInt32, carbonModifiers: UInt32, identifier: UInt32) -> OSStatus {
        installHandlerIfNeeded()
        if let existing = registeredHotKeys.removeValue(forKey: identifier) {
            UnregisterEventHotKey(existing)
        }
        let hotKeyID = EventHotKeyID(
            signature: MacGlobalHotKeyPolicy.hotKeySignature,
            id: identifier
        )
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            registeredHotKeys[identifier] = ref
        }
        return status
    }

    func unregisterAll() {
        for ref in registeredHotKeys.values {
            UnregisterEventHotKey(ref)
        }
        registeredHotKeys.removeAll()
    }

    func tearDown() {
        unregisterAll()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }
}

@MainActor
@Observable
final class MacGlobalHotKeyController {
    var isEnabled: Bool
    var bindings: [MacGlobalHotKeyAction: MacKeyboardShortcut]
    var recordingAction: MacGlobalHotKeyAction? {
        didSet { handleRecordingSuspensionChanged() }
    }
    var failedActions: Set<MacGlobalHotKeyAction>
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private let registrar: any MacGlobalHotKeyRegistrar
    @ObservationIgnored private let performAction: @MainActor (MacGlobalHotKeyAction) -> Void
    @ObservationIgnored private let cancelInAppRecording: @MainActor () -> Void
    @ObservationIgnored private var isStarted: Bool
    @ObservationIgnored private var isSuspendedForInAppRecording: Bool
    @ObservationIgnored private weak var recordingHostWindow: NSWindow?
    @ObservationIgnored nonisolated(unsafe) private var focusObservers: [NSObjectProtocol]
    @ObservationIgnored nonisolated(unsafe) private var terminationObserver: NSObjectProtocol?

    init(
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default,
        registrar: (any MacGlobalHotKeyRegistrar)? = nil,
        performAction: (@MainActor (MacGlobalHotKeyAction) -> Void)? = nil,
        cancelInAppRecording: (@MainActor () -> Void)? = nil
    ) {
        let initial = MacGlobalHotKeyPolicy.decode(
            defaults.data(forKey: MacGlobalHotKeyPolicy.storageKey)
        )
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.registrar = registrar ?? CarbonGlobalHotKeyRegistrar()
        self.performAction = performAction ?? { action in
            MacGlobalHotKeyController.defaultPerform(action)
        }
        self.cancelInAppRecording = cancelInAppRecording ?? {
            MacKeyboardShortcutStore.shared.recordingAction = nil
        }
        self.isEnabled = initial.isEnabled
        self.bindings = initial.bindings
        self.recordingAction = nil
        self.failedActions = []
        self.isStarted = false
        self.isSuspendedForInAppRecording = false
        self.recordingHostWindow = nil
        self.focusObservers = []
        self.terminationObserver = nil

        self.registrar.onHotKeyPressed = { [weak self] identifier in
            self?.handlePressed(identifier: identifier)
        }
    }

    deinit {
        for observer in focusObservers {
            notificationCenter.removeObserver(observer)
        }
        if let terminationObserver {
            notificationCenter.removeObserver(terminationObserver)
        }
    }
}

extension MacGlobalHotKeyController {
    /// 第一次用到时就开始注册,退出时自己撤掉。启动时装应用内快捷键(`MacKeyboardShortcutStore.shared`)
    /// 就会用到它,所以 App 那边不用再记着开、关。
    static let shared: MacGlobalHotKeyController = {
        let controller = MacGlobalHotKeyController()
        controller.startUntilTermination()
        return controller
    }()

    /// `start()`,并在 App 退出前(`NSApplication.willTerminateNotification`)自己 `stop()`。重复调用只挂一次。
    func startUntilTermination() {
        start()
        guard terminationObserver == nil else { return }
        terminationObserver = notificationCenter.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.stop() }
            } else {
                Task { @MainActor [weak self] in self?.stop() }
            }
        }
    }

    var isRecordingSuspended: Bool {
        recordingAction != nil || isSuspendedForInAppRecording
    }

    func start() {
        isStarted = true
        synchronizeRegistrations()
    }

    func stop() {
        isStarted = false
        cancelRecording()
        removeFocusObservers()
        failedActions.removeAll()
        registrar.tearDown()
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        if !enabled {
            recordingAction = nil
        }
        persist()
        synchronizeRegistrations()
    }

    func shortcut(for action: MacGlobalHotKeyAction) -> MacKeyboardShortcut? {
        bindings[action]
    }

    func conflictingAction(
        for shortcut: MacKeyboardShortcut,
        excluding action: MacGlobalHotKeyAction
    ) -> MacGlobalHotKeyAction? {
        MacGlobalHotKeyPolicy.conflictingAction(
            for: shortcut,
            excluding: action,
            in: bindings
        )
    }

    func matchingInAppAction(
        for action: MacGlobalHotKeyAction,
        in inAppShortcuts: [MacKeyboardShortcutAction: MacKeyboardShortcut]
    ) -> MacKeyboardShortcutAction? {
        guard let shortcut = bindings[action] else { return nil }
        return MacGlobalHotKeyPolicy.matchingInAppAction(for: shortcut, in: inAppShortcuts)
    }

    func beginRecording(_ action: MacGlobalHotKeyAction, hostWindow: NSWindow? = NSApp?.keyWindow) {
        let hadInAppRecording = isSuspendedForInAppRecording
        if hadInAppRecording {
            isSuspendedForInAppRecording = false
        }
        recordingHostWindow = hostWindow
        recordingAction = action
        if hadInAppRecording {
            cancelInAppRecording()
        }
    }

    func setInAppRecordingSuspended(_ suspended: Bool) {
        if suspended {
            let hadGlobalRecording = recordingAction != nil
            guard !isSuspendedForInAppRecording || hadGlobalRecording else { return }
            isSuspendedForInAppRecording = true
            if recordingHostWindow == nil {
                recordingHostWindow = NSApp?.keyWindow
            }
            if hadGlobalRecording {
                recordingAction = nil
            } else {
                handleRecordingSuspensionChanged()
            }
        } else {
            guard isSuspendedForInAppRecording else { return }
            isSuspendedForInAppRecording = false
            if recordingAction == nil {
                recordingHostWindow = nil
            }
            handleRecordingSuspensionChanged()
        }
    }

    func cancelRecording() {
        let hadInAppRecording = isSuspendedForInAppRecording
        let hadGlobalRecording = recordingAction != nil
        guard hadInAppRecording || hadGlobalRecording else { return }
        isSuspendedForInAppRecording = false
        recordingHostWindow = nil
        if hadGlobalRecording {
            recordingAction = nil
        } else {
            handleRecordingSuspensionChanged()
        }
        if hadInAppRecording {
            cancelInAppRecording()
        }
    }

    func assign(_ shortcut: MacKeyboardShortcut, to action: MacGlobalHotKeyAction) {
        bindings = MacGlobalHotKeyPolicy.assigning(shortcut, to: action, in: bindings)
        persist()
        synchronizeRegistrations()
    }

    func remove(_ action: MacGlobalHotKeyAction) {
        bindings.removeValue(forKey: action)
        persist()
        synchronizeRegistrations()
    }

    func restoreDefaults() {
        bindings = MacGlobalHotKeyPolicy.defaultBindings
        recordingHostWindow = nil
        recordingAction = nil
        persist()
        synchronizeRegistrations()
    }

    func reloadFromDefaults() {
        let decoded = MacGlobalHotKeyPolicy.decode(
            defaults.data(forKey: MacGlobalHotKeyPolicy.storageKey)
        )
        cancelRecording()
        var changed = false
        if isEnabled != decoded.isEnabled {
            isEnabled = decoded.isEnabled
            changed = true
        }
        if bindings != decoded.bindings {
            bindings = decoded.bindings
            changed = true
        }
        if changed || isStarted {
            synchronizeRegistrations()
        }
    }

    func synchronizeRegistrations() {
        registrar.unregisterAll()
        var failures: Set<MacGlobalHotKeyAction> = []
        guard isStarted, isEnabled, !isRecordingSuspended else {
            if failedActions != failures { failedActions = failures }
            return
        }
        for action in MacGlobalHotKeyAction.allCases {
            guard let shortcut = bindings[action],
                  MacGlobalHotKeyPolicy.validate(shortcut) == .accepted else { continue }
            let status = registrar.register(
                keyCode: UInt32(shortcut.keyCode),
                carbonModifiers: MacGlobalHotKeyPolicy.carbonModifiers(from: shortcut.modifiers),
                identifier: action.hotKeyIdentifier
            )
            if status != noErr {
                failures.insert(action)
            }
        }
        if failedActions != failures {
            failedActions = failures
        }
    }

    private func handleRecordingSuspensionChanged() {
        updateFocusObservers()
        synchronizeRegistrations()
    }

    private func handleFocusLossNotification(
        name: Notification.Name,
        resignedWindowID: ObjectIdentifier?
    ) {
        if name == NSWindow.didResignKeyNotification,
           let host = recordingHostWindow,
           ObjectIdentifier(host) != resignedWindowID {
            return
        }
        cancelRecording()
    }

    private func updateFocusObservers() {
        if isRecordingSuspended {
            guard focusObservers.isEmpty else { return }
            let names: [Notification.Name] = [
                NSApplication.didResignActiveNotification,
                NSWindow.didResignKeyNotification,
            ]
            focusObservers = names.map { name in
                notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                    let resignedWindowID = note.object.map { ObjectIdentifier($0 as AnyObject) }
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            self?.handleFocusLossNotification(name: name, resignedWindowID: resignedWindowID)
                        }
                    } else {
                        Task { @MainActor [weak self] in
                            self?.handleFocusLossNotification(name: name, resignedWindowID: resignedWindowID)
                        }
                    }
                }
            }
        } else {
            removeFocusObservers()
        }
    }

    private func removeFocusObservers() {
        guard !focusObservers.isEmpty else { return }
        for observer in focusObservers {
            notificationCenter.removeObserver(observer)
        }
        focusObservers.removeAll()
    }

    private func handlePressed(identifier: UInt32) {
        guard isEnabled, !isRecordingSuspended,
              let action = MacGlobalHotKeyAction.from(hotKeyIdentifier: identifier) else { return }
        performAction(action)
    }

    private func persist() {
        let configuration = MacGlobalHotKeyConfiguration(isEnabled: isEnabled, bindings: bindings)
        defaults.set(
            MacGlobalHotKeyPolicy.encode(configuration),
            forKey: MacGlobalHotKeyPolicy.storageKey
        )
    }

    private static func defaultPerform(_ action: MacGlobalHotKeyAction) {
        PrimuseAppDelegate.shared?.performKeyboardShortcut(action.keyboardShortcutAction)
    }
}

extension MacGlobalHotKeyAction {
    var localizedTitle: String {
        keyboardShortcutAction.localizedTitle
    }
}
#endif
