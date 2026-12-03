#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

struct MacSTKeyboardShortcutsView: View {
    @State private var store = MacKeyboardShortcutStore.shared
    @State private var pendingAssignment: PendingShortcutAssignment?
    @State private var recorderMessage: String?

    private let playbackActions: [MacKeyboardShortcutAction] = [
        .playPause, .nextTrack, .previousTrack,
        .seekForward, .seekBackward,
        .shuffle, .repeatMode,
        .volumeUp, .volumeDown, .toggleMute,
        .toggleLike,
    ]
    private let windowActions: [MacKeyboardShortcutAction] = [
        .showMiniPlayer, .showDesktopLyrics, .toggleDesktopLyricsLock,
        .toggleLyricsIsland, .toggleMenuBarLyrics, .toggleFullScreenPlayer, .openMainWindow,
    ]
    private let navigationActions: [MacKeyboardShortcutAction] = [
        .focusSearch, .toggleQueuePanel, .toggleNowPlaying,
        .openEqualizer, .locateCurrentSong, .editCurrentSongTags,
        .navigateBack, .navigateForward,
    ]

    var body: some View {
        MacSTSection(
            String(localized: "keyboard_shortcuts_recorder_title"),
            hint: String(localized: "keyboard_shortcuts_recorder_hint")
        ) {
            shortcutRecorder
        }

        shortcutSection(
            title: String(localized: "keyboard_shortcuts_playback_section"),
            actions: playbackActions
        )
        shortcutSection(
            title: String(localized: "keyboard_shortcuts_window_section"),
            actions: windowActions
        )
        shortcutSection(
            title: String(localized: "keyboard_shortcuts_navigation_section"),
            actions: navigationActions
        )

        Text(String(localized: "keyboard_shortcuts_builtin_hint"))
            .font(.system(size: 11))
            .foregroundStyle(PMColor.textMuted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

        HStack {
            Text(String(localized: "keyboard_shortcuts_changes_apply_immediately"))
                .font(.system(size: 10.5))
                .foregroundStyle(PMColor.textFaint)
            Spacer()
            MacSTButton(
                title: String(localized: "keyboard_shortcuts_restore_defaults"),
                systemImage: "arrow.counterclockwise"
            ) {
                store.restoreDefaults()
                recorderMessage = nil
            }
        }
        .settingsAnchor("keyboard.restoreDefaults")
        .padding(.horizontal, 14)
        .padding(.bottom, 22)
        .alert(item: $pendingAssignment) { pending in
            Alert(
                title: Text(String(localized: "keyboard_shortcuts_conflict_title")),
                message: Text(String(
                    format: String(localized: "keyboard_shortcuts_conflict_message_format"),
                    pending.shortcut.displayString,
                    pending.conflictingAction.localizedTitle
                )),
                primaryButton: .default(Text(String(localized: "keyboard_shortcuts_replace"))) {
                    store.assign(pending.shortcut, to: pending.action)
                    recorderMessage = nil
                },
                secondaryButton: .cancel()
            )
        }
        .onChange(of: store.recordingAction) { _, newAction in
            if newAction == nil {
                recorderMessage = nil
            }
        }
        .onDisappear {
            store.recordingAction = nil
            pendingAssignment = nil
            recorderMessage = nil
        }

        MacSTGlobalHotKeysSection()
    }

    private var shortcutRecorder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PMColor.bgElev)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    store.recordingAction == nil
                        ? PMColor.cardBorder
                        : PMColor.brand.opacity(0.72),
                    lineWidth: store.recordingAction == nil ? 0.5 : 1
                )

            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(PMColor.brand.opacity(store.recordingAction == nil ? 0.12 : 0.2))
                        .frame(width: 42, height: 42)
                    Image(systemName: store.recordingAction == nil ? "keyboard" : "record.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(PMColor.brand)
                        .symbolEffect(.pulse, isActive: store.recordingAction != nil)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: recorderTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                    Text(verbatim: recorderSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(recorderMessage == nil ? PMColor.textFaint : PMColor.warn)
                        .lineLimit(2)
                }

                Spacer(minLength: 12)

                if store.recordingAction != nil {
                    MacSTButton(title: String(localized: "Cancel")) {
                        store.recordingAction = nil
                        recorderMessage = nil
                    }
                } else {
                    Text(String(localized: "keyboard_shortcuts_click_a_keycap"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(PMColor.textFaint)
                }
            }
            .padding(14)
        }
        .frame(minHeight: 70)
        .background {
            MacShortcutRecorderBridge(
                isRecording: store.recordingAction != nil,
                onKeyDown: handleRecordedEvent,
                onCancelRecording: {
                    store.recordingAction = nil
                    recorderMessage = nil
                }
            )
        }
    }

    @ViewBuilder
    private func shortcutSection(
        title: String,
        actions: [MacKeyboardShortcutAction]
    ) -> some View {
        MacSTSection(title) {
            MacSTGroup {
                ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
                    MacSTShortcutRow(
                        action: action,
                        shortcut: store.shortcut(for: action),
                        isRecording: store.recordingAction == action,
                        divider: index != 0,
                        onRecord: {
                            store.recordingAction = action
                            recorderMessage = nil
                        },
                        onClear: {
                            store.remove(action)
                            if store.recordingAction == action {
                                store.recordingAction = nil
                            }
                        }
                    )
                    .settingsAnchor("keyboard." + action.rawValue)
                }
            }
        }
    }

    private var recorderTitle: String {
        guard let action = store.recordingAction else {
            return String(localized: "keyboard_shortcuts_recorder_idle")
        }
        return String(
            format: String(localized: "keyboard_shortcuts_recording_format"),
            action.localizedTitle
        )
    }

    private var recorderSubtitle: String {
        if let recorderMessage { return recorderMessage }
        if store.recordingAction == nil {
            return String(localized: "keyboard_shortcuts_recorder_idle_hint")
        }
        return String(localized: "keyboard_shortcuts_press_combination")
    }

    private func handleRecordedEvent(_ event: NSEvent) {
        guard let action = store.recordingAction else { return }
        if event.keyCode == 53 {
            store.recordingAction = nil
            recorderMessage = nil
            return
        }
        let shortcut = MacKeyboardShortcut.appKitShortcut(from: event)
        switch MacKeyboardShortcutPolicy.validate(shortcut) {
        case .reserved:
            recorderMessage = String(localized: "keyboard_shortcuts_reserved_key")
        case .modifierRequired:
            recorderMessage = String(localized: "keyboard_shortcuts_modifier_required")
        case .accepted:
            store.recordingAction = nil
            if let conflict = store.conflictingAction(for: shortcut, excluding: action) {
                pendingAssignment = PendingShortcutAssignment(
                    action: action,
                    shortcut: shortcut,
                    conflictingAction: conflict
                )
            } else {
                store.assign(shortcut, to: action)
                recorderMessage = nil
            }
        }
    }
}

private struct PendingShortcutAssignment: Identifiable {
    let id = UUID()
    let action: MacKeyboardShortcutAction
    let shortcut: MacKeyboardShortcut
    let conflictingAction: MacKeyboardShortcutAction
}

private struct MacSTShortcutRow: View {
    let action: MacKeyboardShortcutAction
    let shortcut: MacKeyboardShortcut?
    let isRecording: Bool
    let divider: Bool
    let onRecord: () -> Void
    let onClear: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if divider {
                Rectangle().fill(PMColor.divider).frame(height: 0.5)
            }
            HStack(spacing: 12) {
                Text(verbatim: action.localizedTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(PMColor.text)
                Spacer(minLength: 12)

                if shortcut != nil {
                    Button(action: onClear) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(PMColor.textFaint)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text(String(localized: "keyboard_shortcuts_clear")))
                    .accessibilityLabel(Text(String(localized: "keyboard_shortcuts_clear")))
                }

                Button(action: onRecord) {
                    Text(verbatim: isRecording
                         ? String(localized: "keyboard_shortcuts_recording_short")
                         : shortcut?.displayString
                            ?? String(localized: "keyboard_shortcuts_not_set"))
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(isRecording ? Color.white : PMColor.text)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 82, minHeight: 25)
                        .background(
                            isRecording ? PMColor.brand : PMColor.glassBtn,
                            in: .rect(cornerRadius: 6)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    isRecording ? PMColor.brand : PMColor.dividerStrong,
                                    lineWidth: 0.5
                                )
                        }
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 43)
        }
    }
}

private struct MacShortcutRecorderBridge: NSViewRepresentable {
    let isRecording: Bool
    let onKeyDown: (NSEvent) -> Void
    let onCancelRecording: () -> Void

    func makeNSView(context: Context) -> MacShortcutRecorderNSView {
        let view = MacShortcutRecorderNSView()
        view.onKeyDown = onKeyDown
        view.onCancelRecording = onCancelRecording
        return view
    }

    func updateNSView(_ nsView: MacShortcutRecorderNSView, context: Context) {
        nsView.onKeyDown = onKeyDown
        nsView.onCancelRecording = onCancelRecording
        nsView.isRecording = isRecording
        if isRecording, nsView.window?.firstResponder !== nsView {
            nsView.window?.makeFirstResponder(nsView)
        } else if !isRecording, nsView.window?.firstResponder === nsView {
            nsView.window?.makeFirstResponder(nil)
        }
    }
}

private final class MacRecorderEventBox: @unchecked Sendable {
    let event: NSEvent
    init(_ event: NSEvent) { self.event = event }
}

final class MacShortcutRecorderNSView: NSView {
    var onKeyDown: ((NSEvent) -> Void)?
    var onCancelRecording: (() -> Void)?
    var isRecording = false {
        didSet { updateRecordingMonitor() }
    }
    nonisolated(unsafe) private var recordingMonitor: Any?
    nonisolated(unsafe) private var cancelObservers: [NSObjectProtocol] = []
    private weak var observedWindow: NSWindow?

    deinit {
        if let recordingMonitor {
            NSEvent.removeMonitor(recordingMonitor)
        }
        for observer in cancelObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override var acceptsFirstResponder: Bool { isRecording }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateRecordingMonitor()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            removeRecordingMonitor()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording else {
            return super.performKeyEquivalent(with: event)
        }
        guard !event.isARepeat else { return true }
        onKeyDown?(event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }
        guard !event.isARepeat else { return }
        onKeyDown?(event)
    }

    private func updateRecordingMonitor() {
        guard isRecording, let hostWindow = window else {
            removeRecordingMonitor()
            return
        }
        if observedWindow !== hostWindow {
            removeCancelObservers()
            observedWindow = hostWindow
            let center = NotificationCenter.default
            let cancelHandler: @Sendable (Notification) -> Void = { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isRecording else { return }
                    self.isRecording = false
                    self.onCancelRecording?()
                }
            }
            cancelObservers = [
                center.addObserver(
                    forName: NSWindow.didResignKeyNotification,
                    object: hostWindow,
                    queue: .main,
                    using: cancelHandler
                ),
                center.addObserver(
                    forName: NSApplication.didResignActiveNotification,
                    object: nil,
                    queue: .main,
                    using: cancelHandler
                ),
            ]
        }
        guard recordingMonitor == nil else { return }
        recordingMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let box = MacRecorderEventBox(event)
            let result: MacRecorderEventBox? = MainActor.assumeIsolated {
                guard let self, self.isRecording, let hostWindow = self.window else {
                    return box
                }
                let targetWindow = box.event.window ?? NSApp?.keyWindow
                guard targetWindow === hostWindow else { return box }
                if !box.event.isARepeat {
                    self.onKeyDown?(box.event)
                }
                return nil
            }
            return result?.event
        }
    }

    private func removeRecordingMonitor() {
        if let recordingMonitor {
            NSEvent.removeMonitor(recordingMonitor)
            self.recordingMonitor = nil
        }
        removeCancelObservers()
    }

    private func removeCancelObservers() {
        for observer in cancelObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        cancelObservers.removeAll()
        observedWindow = nil
    }
}
#endif
