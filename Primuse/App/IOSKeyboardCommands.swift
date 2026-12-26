#if os(iOS)
import GameController
import Observation
import PrimuseKit
import SwiftUI
import UIKit

@MainActor
struct IOSKeyboardSceneActions {
    let windowProvider: @MainActor () -> UIWindow?
    let focusSearch: @MainActor () -> Void
    let openSettings: @MainActor () -> Void
    let selectTab: @MainActor (Int) -> Void
    let toggleNowPlaying: @MainActor () -> Void
    let toggleQueue: @MainActor () -> Void
    let toggleLike: @MainActor () -> Void
    let navigateBack: @MainActor () -> Void

    var window: UIWindow? { windowProvider() }
}

private struct IOSKeyboardSceneActionsKey: FocusedValueKey {
    typealias Value = IOSKeyboardSceneActions
}

extension FocusedValues {
    var iosKeyboardSceneActions: IOSKeyboardSceneActions? {
        get { self[IOSKeyboardSceneActionsKey.self] }
        set { self[IOSKeyboardSceneActionsKey.self] = newValue }
    }
}

@MainActor
@Observable
final class IOSKeyboardTextInputObserver {
    private(set) var isEditingText = false
    @ObservationIgnored private let activeEditors = NSHashTable<UIResponder>.weakObjects()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var started = false

    private init() {}
}

extension IOSKeyboardTextInputObserver {
    static let shared = IOSKeyboardTextInputObserver()

    func startIfNeeded() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        let beginNames: [Notification.Name] = [
            UITextField.textDidBeginEditingNotification,
            UITextView.textDidBeginEditingNotification,
        ]
        for name in beginNames {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let editor = note.object as? UIResponder
                MainActor.assumeIsolated {
                    self?.noteEditingBegan(editor)
                }
            })
        }
        let endNames: [Notification.Name] = [
            UITextField.textDidEndEditingNotification,
            UITextView.textDidEndEditingNotification,
        ]
        for name in endNames {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let editor = note.object as? UIResponder
                MainActor.assumeIsolated {
                    self?.noteEditingEnded(editor)
                }
            })
        }
        observers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileActiveEditors()
            }
        })
    }

    private func noteEditingBegan(_ editor: UIResponder?) {
        if let editor {
            activeEditors.add(editor)
        }
        isEditingText = true
    }

    private func noteEditingEnded(_ editor: UIResponder?) {
        if let editor {
            activeEditors.remove(editor)
        }
        reconcileActiveEditors()
    }

    private func reconcileActiveEditors() {
        for candidate in activeEditors.allObjects where !Self.isEditorActive(candidate) {
            activeEditors.remove(candidate)
        }
        isEditingText = !activeEditors.allObjects.isEmpty
    }

    private static func isEditorActive(_ responder: UIResponder) -> Bool {
        if let textField = responder as? UITextField {
            return textField.window != nil && (textField.isEditing || textField.isFirstResponder)
        }
        if let textView = responder as? UITextView {
            return textView.window != nil && textView.isFirstResponder
        }
        return responder.isFirstResponder
    }
}

@MainActor
final class IOSKeyboardHardwareKeyObserver {
    static let shared = IOSKeyboardHardwareKeyObserver()

    private static let modifierKeyCodes: Set<GCKeyCode> = [
        .leftControl,
        .rightControl,
        .leftShift,
        .rightShift,
        .leftAlt,
        .rightAlt,
        .leftGUI,
        .rightGUI,
        .capsLock,
    ]

    private var gate = IOSKeyboardRepeatGate()
    private var started = false
    private var observers: [NSObjectProtocol] = []

    private init() {}

    func startIfNeeded() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .GCKeyboardDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.attachToCoalescedKeyboard()
            }
        })
        observers.append(center.addObserver(
            forName: .GCKeyboardDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.gate.reset()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.gate.reset()
            }
        })
        attachToCoalescedKeyboard()
    }

    func shouldPerform(_ action: IOSKeyboardCommandAction) -> Bool {
        startIfNeeded()
        return gate.shouldPerform(action, isHardwareKeyHeld: isNonModifierKeyPressed())
    }

    private func attachToCoalescedKeyboard() {
        guard let keyboard = GCKeyboard.coalesced else { return }
        keyboard.handlerQueue = .main
        keyboard.keyboardInput?.keyChangedHandler = { [weak self] _, _, keyCode, pressed in
            guard !Self.modifierKeyCodes.contains(keyCode), !pressed else { return }
            MainActor.assumeIsolated {
                self?.gate.noteNonModifierKeyReleased()
            }
        }
    }

    private func isNonModifierKeyPressed() -> Bool {
        guard let input = GCKeyboard.coalesced?.keyboardInput, input.isAnyKeyPressed else {
            return false
        }
        let modifierButtons = Set(Self.modifierKeyCodes.compactMap { input.button(forKeyCode: $0) })
        return input.allButtons.contains { button in
            button.isPressed && !modifierButtons.contains(button)
        }
    }
}

/// Hardware keyboard commands for iPadOS and iOS. SwiftUI exposes these in the
/// native Command-hold HUD and routes scene-specific actions to the focused window.
struct IOSKeyboardCommands: Commands {
    @FocusedValue(\.iosKeyboardSceneActions) private var sceneActions

    var body: some Commands {
        let audioEngine = AppServices.shared.playerService.audioEngine
        let textInput = IOSKeyboardTextInputObserver.shared

        CommandMenu("playback_menu") {
            Button("play_pause") {
                IOSKeyboardCommandDispatcher.performPlayPause(in: sceneActions?.window)
            }
            .keyboardShortcut(
                IOSKeyboardCommandPolicy.allowsBareSpaceShortcut(isEditingText: textInput.isEditingText)
                    ? KeyboardShortcut(.space, modifiers: [])
                    : nil
            )

            Button("next_song") {
                IOSKeyboardCommandDispatcher.performNextTrack()
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)

            Button("previous_song") {
                IOSKeyboardCommandDispatcher.performPreviousTrack()
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)

            Button("ios_keyboard_seek_forward") {
                IOSKeyboardCommandDispatcher.performSeek(.forward)
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])

            Button("ios_keyboard_seek_backward") {
                IOSKeyboardCommandDispatcher.performSeek(.backward)
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])

            Divider()

            Button("shuffle") {
                IOSKeyboardCommandDispatcher.performToggleShuffle()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])

            Button("repeat") {
                IOSKeyboardCommandDispatcher.performCycleRepeatMode()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])

            Button("ios_keyboard_toggle_like") {
                IOSKeyboardCommandDispatcher.performSceneAction(.toggleLike) {
                    sceneActions?.toggleLike()
                }
            }
            .keyboardShortcut("l", modifiers: .command)

            if IOSKeyboardCommandPolicy.showsVolumeCommands(
                applicationVolumeEnabled: audioEngine.applicationVolumeEnabled
            ) {
                Divider()

                Button("volume_up") {
                    IOSKeyboardCommandDispatcher.performAdjustVolume(by: IOSKeyboardCommandPolicy.volumeStep)
                }
                .keyboardShortcut(.upArrow, modifiers: .command)

                Button("volume_down") {
                    IOSKeyboardCommandDispatcher.performAdjustVolume(by: -IOSKeyboardCommandPolicy.volumeStep)
                }
                .keyboardShortcut(.downArrow, modifiers: .command)
            }
        }

        CommandMenu("ios_keyboard_navigation_menu") {
            Button("search_title") {
                IOSKeyboardCommandDispatcher.performSceneAction(.focusSearch) {
                    sceneActions?.focusSearch()
                }
            }
            .keyboardShortcut("f", modifiers: .command)

            Button("home_title") {
                IOSKeyboardCommandDispatcher.performSceneAction(.selectHome) {
                    sceneActions?.selectTab(0)
                }
            }
            .keyboardShortcut("1", modifiers: .command)

            Button("library_title") {
                IOSKeyboardCommandDispatcher.performSceneAction(.selectLibrary) {
                    sceneActions?.selectTab(1)
                }
            }
            .keyboardShortcut("2", modifiers: .command)

            Divider()

            Button("ios_keyboard_toggle_now_playing") {
                IOSKeyboardCommandDispatcher.performSceneAction(.toggleNowPlaying) {
                    sceneActions?.toggleNowPlaying()
                }
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])

            Button("ios_keyboard_toggle_queue") {
                IOSKeyboardCommandDispatcher.performSceneAction(.toggleQueue) {
                    sceneActions?.toggleQueue()
                }
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])

            Button("ios_keyboard_navigate_back") {
                IOSKeyboardCommandDispatcher.performSceneAction(.navigateBack) {
                    sceneActions?.navigateBack()
                }
            }
            .keyboardShortcut("[", modifiers: .command)
        }

        CommandGroup(replacing: .appSettings) {
            Button("settings_title") {
                IOSKeyboardCommandDispatcher.performSceneAction(.openSettings) {
                    sceneActions?.openSettings()
                }
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }
}

@MainActor
enum IOSKeyboardCommandDispatcher {
    static func performPlayPause(in preferredWindow: UIWindow? = nil) {
        guard IOSKeyboardHardwareKeyObserver.shared.shouldPerform(.playPause) else { return }
        guard !hasActiveTextInput(in: preferredWindow) else { return }
        AppServices.shared.playerService.togglePlayPause()
    }

    static func performNextTrack() {
        guard IOSKeyboardHardwareKeyObserver.shared.shouldPerform(.nextTrack) else { return }
        Task { await AppServices.shared.playerService.next() }
    }

    static func performPreviousTrack() {
        guard IOSKeyboardHardwareKeyObserver.shared.shouldPerform(.previousTrack) else { return }
        Task { await AppServices.shared.playerService.previous() }
    }

    static func performSeek(_ direction: IOSKeyboardSeekDirection) {
        let action: IOSKeyboardCommandAction = direction == .forward ? .seekForward : .seekBackward
        guard IOSKeyboardHardwareKeyObserver.shared.shouldPerform(action) else { return }
        let player = AppServices.shared.playerService
        switch IOSKeyboardCommandPolicy.seekDispatch(
            direction: direction,
            hasCurrentSong: player.currentSong != nil,
            isLiveRadio: player.isLiveRadio,
            isSpokenWord: player.currentItemIsSpokenWord,
            currentTime: player.interpolatedTime(),
            duration: player.duration
        ) {
        case .skipSpokenWordForward:
            player.skipSpokenWordForward()
        case .skipSpokenWordBackward:
            player.skipSpokenWordBackward()
        case .seekMusic(let target):
            player.seek(to: target)
        case .ignore:
            break
        }
    }

    static func performToggleShuffle() {
        guard IOSKeyboardHardwareKeyObserver.shared.shouldPerform(.toggleShuffle) else { return }
        AppServices.shared.playerService.shuffleEnabled.toggle()
    }

    static func performCycleRepeatMode() {
        guard IOSKeyboardHardwareKeyObserver.shared.shouldPerform(.cycleRepeatMode) else { return }
        let player = AppServices.shared.playerService
        player.repeatMode = IOSKeyboardCommandPolicy.nextRepeatMode(from: player.repeatMode)
    }

    static func performAdjustVolume(by delta: Float) {
        let action: IOSKeyboardCommandAction = delta >= 0 ? .volumeUp : .volumeDown
        guard IOSKeyboardHardwareKeyObserver.shared.shouldPerform(action) else { return }
        let player = AppServices.shared.playerService
        if player.castingVolume != nil { return player.adjustPlaybackVolume(by: delta) }
        let engine = player.audioEngine
        guard let next = IOSKeyboardCommandPolicy.adjustedVolume(
            current: engine.userVolume,
            delta: delta,
            applicationVolumeEnabled: engine.applicationVolumeEnabled
        ) else { return }
        player.setPlaybackVolume(next)
    }

    static func performSceneAction(
        _ action: IOSKeyboardCommandAction,
        perform: @MainActor () -> Void
    ) {
        guard IOSKeyboardHardwareKeyObserver.shared.shouldPerform(action) else { return }
        perform()
    }

    private static func hasActiveTextInput(in preferredWindow: UIWindow?) -> Bool {
        if IOSKeyboardTextInputObserver.shared.isEditingText {
            return true
        }
        var windowsToInspect: [UIWindow] = []
        if let preferredWindow {
            windowsToInspect.append(preferredWindow)
            if let sceneWindows = preferredWindow.windowScene?.windows {
                for window in sceneWindows where window !== preferredWindow {
                    windowsToInspect.append(window)
                }
            }
        } else {
            windowsToInspect = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .filter { $0.activationState == .foregroundActive }
                .flatMap(\.windows)
        }
        for window in windowsToInspect where !window.isHidden {
            if let responder = findFirstResponder(in: window), responder is UITextInput {
                return true
            }
        }
        return false
    }

    private static func findFirstResponder(in view: UIView) -> UIResponder? {
        if view.isFirstResponder { return view }
        for subview in view.subviews {
            if let responder = findFirstResponder(in: subview) {
                return responder
            }
        }
        return nil
    }
}
#endif
