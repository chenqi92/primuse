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
    @ObservationIgnored nonisolated(unsafe) private var focusObservers: [NSObjectProtocol]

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
        self.focusObservers = []

        self.registrar.onHotKeyPressed = { [weak self] identifier in
            self?.handlePressed(identifier: identifier)
        }
    }

    deinit {
        for observer in focusObservers {
            notificationCenter.removeObserver(observer)
        }
    }
}

extension MacGlobalHotKeyController {
    static let shared = MacGlobalHotKeyController()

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

    func beginRecording(_ action: MacGlobalHotKeyAction) {
        let hadInAppRecording = isSuspendedForInAppRecording
        if hadInAppRecording {
            isSuspendedForInAppRecording = false
        }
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
            if hadGlobalRecording {
                recordingAction = nil
            } else {
                handleRecordingSuspensionChanged()
            }
        } else {
            guard isSuspendedForInAppRecording else { return }
            isSuspendedForInAppRecording = false
            handleRecordingSuspensionChanged()
        }
    }

    func cancelRecording() {
        let hadInAppRecording = isSuspendedForInAppRecording
        let hadGlobalRecording = recordingAction != nil
        guard hadInAppRecording || hadGlobalRecording else { return }
        isSuspendedForInAppRecording = false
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
        recordingAction = nil
        persist()
        synchronizeRegistrations()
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

    private func updateFocusObservers() {
        if isRecordingSuspended {
            guard focusObservers.isEmpty else { return }
            let names: [Notification.Name] = [
                NSApplication.didResignActiveNotification,
                NSWindow.didResignKeyNotification,
            ]
            focusObservers = names.map { name in
                notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { self?.cancelRecording() }
                    } else {
                        Task { @MainActor [weak self] in self?.cancelRecording() }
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
        guard let delegate = PrimuseAppDelegate.shared else { return }
        if let shortcutAction = action.keyboardShortcutAction {
            delegate.performKeyboardShortcut(shortcutAction)
            return
        }
        switch action {
        case .toggleMute:
            delegate.performToggleMute()
        case .toggleLike:
            delegate.performToggleLike()
        default:
            break
        }
    }
}

extension MacGlobalHotKeyAction {
    var localizedTitle: String {
        switch self {
        case .playPause: return String(localized: "play_pause")
        case .nextTrack: return String(localized: "next_song")
        case .previousTrack: return String(localized: "previous_song")
        case .volumeUp: return String(localized: "volume_up")
        case .volumeDown: return String(localized: "volume_down")
        case .toggleMute: return String(localized: "global_hotkeys_toggle_mute")
        case .toggleLike: return String(localized: "global_hotkeys_toggle_like")
        case .showDesktopLyrics: return String(localized: "show_desktop_lyrics")
        case .toggleDesktopLyricsLock: return String(localized: "toggle_desktop_lyrics_lock")
        case .toggleLyricsIsland: return String(localized: "desktop_lyrics_island")
        case .toggleMenuBarLyrics: return String(localized: "menu_bar_lyrics")
        case .showMiniPlayer: return String(localized: "mini_player")
        case .openMainWindow: return String(localized: "open_main_window")
        }
    }
}
#endif
