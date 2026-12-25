#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

struct MacSTGlobalHotKeysSection: View {
    @State private var controller = MacGlobalHotKeyController.shared
    @State private var inAppShortcutStore = MacKeyboardShortcutStore.shared
    @State private var pendingAssignment: PendingGlobalHotKeyAssignment?
    @State private var recorderMessage: String?
    @State private var showsClearAllConfirm = false

    var body: some View {
        MacSTSection(
            String(localized: "global_hotkeys_section_title"),
            help: String(localized: "global_hotkeys_section_hint")
        ) {
            MacSTGroup {
                MacSTRow(
                    String(localized: "global_hotkeys_enable_title"),
                    help: String(localized: "global_hotkeys_enable_subtitle"),
                    divider: false
                ) {
                    MacSTToggle(isOn: Binding(
                        snapshot: controller.isEnabled,
                        set: { enabled in
                            controller.setEnabled(enabled)
                            if !enabled { recorderMessage = nil }
                        }
                    ))
                }
                .settingsAnchor("keyboard.globalHotKeys")
            }

            if controller.isEnabled {
                recorderBanner
                    .padding(.top, 10)

                MacSTGroup {
                    ForEach(Array(MacGlobalHotKeyAction.allCases.enumerated()), id: \.offset) { index, action in
                        MacSTGlobalHotKeyRow(
                            action: action,
                            shortcut: controller.shortcut(for: action),
                            isRecording: controller.recordingAction == action,
                            hasRegistrationFailure: controller.failedActions.contains(action),
                            matchingInAppAction: controller.matchingInAppAction(
                                for: action,
                                in: inAppShortcutStore.shortcuts
                            ),
                            divider: index != 0,
                            onRecord: {
                                controller.beginRecording(action)
                                recorderMessage = nil
                            },
                            onClear: {
                                controller.remove(action)
                                if controller.recordingAction == action {
                                    controller.recordingAction = nil
                                }
                            }
                        )
                    }
                }
                .padding(.top, 10)

                HStack {
                    Spacer()
                    MacSTButton(
                        title: String(localized: "global_hotkeys_clear_all"),
                        systemImage: "arrow.counterclockwise",
                        destructive: true
                    ) {
                        showsClearAllConfirm = true
                    }
                    .disabled(controller.bindings.isEmpty)
                    .confirmationDialog(
                        String(localized: "global_hotkeys_clear_all"),
                        isPresented: $showsClearAllConfirm,
                        titleVisibility: .visible
                    ) {
                        Button(String(localized: "global_hotkeys_clear_all"), role: .destructive) {
                            controller.restoreDefaults()
                            recorderMessage = nil
                        }
                        Button(String(localized: "cancel"), role: .cancel) {}
                    }
                }
                .padding(.top, 8)
            }
        }
        .alert(item: $pendingAssignment) { pending in
            Alert(
                title: Text(String(localized: "keyboard_shortcuts_conflict_title")),
                message: Text(String(
                    format: String(localized: "keyboard_shortcuts_conflict_message_format"),
                    pending.shortcut.displayString,
                    pending.conflictingAction.localizedTitle
                )),
                primaryButton: .default(Text(String(localized: "keyboard_shortcuts_replace"))) {
                    controller.assign(pending.shortcut, to: pending.action)
                    recorderMessage = nil
                },
                secondaryButton: .cancel()
            )
        }
        .onChange(of: controller.recordingAction) { _, newAction in
            if newAction == nil {
                recorderMessage = nil
            }
        }
        .onDisappear {
            controller.recordingAction = nil
            pendingAssignment = nil
            recorderMessage = nil
            showsClearAllConfirm = false
        }
    }

    private var recorderBanner: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PMColor.bgElev)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    controller.recordingAction == nil
                        ? PMColor.cardBorder
                        : PMColor.brand.opacity(0.72),
                    lineWidth: controller.recordingAction == nil ? 0.5 : 1
                )

            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(PMColor.brand.opacity(controller.recordingAction == nil ? 0.12 : 0.2))
                        .frame(width: 38, height: 38)
                    Image(systemName: controller.recordingAction == nil ? "globe" : "record.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(PMColor.brand)
                        .symbolEffect(.pulse, isActive: controller.recordingAction != nil)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: recorderTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                    Text(verbatim: recorderSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(recorderMessage == nil ? PMColor.textFaint : PMColor.warn)
                        .lineLimit(2)
                }

                Spacer(minLength: 12)

                if controller.recordingAction != nil {
                    MacSTButton(title: String(localized: "Cancel")) {
                        controller.recordingAction = nil
                        recorderMessage = nil
                    }
                } else {
                    Text(String(localized: "keyboard_shortcuts_click_a_keycap"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(PMColor.textFaint)
                }
            }
            .padding(12)
        }
        .frame(minHeight: 62)
        .background {
            MacGlobalHotKeyRecorderBridge(
                isRecording: controller.recordingAction != nil,
                onKeyDown: handleRecordedEvent
            )
        }
    }

    private var recorderTitle: String {
        guard let action = controller.recordingAction else {
            return String(localized: "global_hotkeys_recorder_idle")
        }
        return String(
            format: String(localized: "keyboard_shortcuts_recording_format"),
            action.localizedTitle
        )
    }

    private var recorderSubtitle: String {
        if let recorderMessage { return recorderMessage }
        if controller.recordingAction == nil {
            return String(localized: "global_hotkeys_recorder_idle_hint")
        }
        return String(localized: "global_hotkeys_press_combination")
    }

    private func handleRecordedEvent(_ event: NSEvent) {
        guard let action = controller.recordingAction else { return }
        if event.keyCode == 53 {
            controller.recordingAction = nil
            recorderMessage = nil
            return
        }
        let shortcut = MacKeyboardShortcut.appKitShortcut(from: event)
        switch MacGlobalHotKeyPolicy.validate(shortcut) {
        case .reserved:
            recorderMessage = String(localized: "keyboard_shortcuts_reserved_key")
        case .modifierRequired:
            recorderMessage = String(localized: "global_hotkeys_modifier_required")
        case .optionOnlyNotAllowed:
            recorderMessage = String(localized: "global_hotkeys_option_only_unsupported")
        case .accepted:
            controller.recordingAction = nil
            if let conflict = controller.conflictingAction(for: shortcut, excluding: action) {
                pendingAssignment = PendingGlobalHotKeyAssignment(
                    action: action,
                    shortcut: shortcut,
                    conflictingAction: conflict
                )
            } else {
                controller.assign(shortcut, to: action)
                recorderMessage = nil
            }
        }
    }
}

private struct PendingGlobalHotKeyAssignment: Identifiable {
    let id = UUID()
    let action: MacGlobalHotKeyAction
    let shortcut: MacKeyboardShortcut
    let conflictingAction: MacGlobalHotKeyAction
}

private struct MacSTGlobalHotKeyRow: View {
    let action: MacGlobalHotKeyAction
    let shortcut: MacKeyboardShortcut?
    let isRecording: Bool
    let hasRegistrationFailure: Bool
    let matchingInAppAction: MacKeyboardShortcutAction?
    let divider: Bool
    let onRecord: () -> Void
    let onClear: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if divider {
                Rectangle().fill(PMColor.divider).frame(height: 0.5)
            }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: action.localizedTitle)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(PMColor.text)
                    if hasRegistrationFailure {
                        Text(String(localized: "global_hotkeys_registration_failed"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(PMColor.warn)
                    }
                    if let matchingInAppAction {
                        Text(verbatim: String(
                            format: String(localized: "global_hotkeys_in_app_conflict_format"),
                            matchingInAppAction.localizedTitle
                        ))
                        .font(.system(size: 10.5))
                        .foregroundStyle(PMColor.warn)
                    }
                }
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
            .padding(.vertical, 6)
            .frame(minHeight: 43)
        }
    }
}

private struct MacGlobalHotKeyRecorderBridge: NSViewRepresentable {
    let isRecording: Bool
    let onKeyDown: (NSEvent) -> Void

    func makeNSView(context: Context) -> MacGlobalHotKeyRecorderNSView {
        let view = MacGlobalHotKeyRecorderNSView()
        view.onKeyDown = onKeyDown
        return view
    }

    func updateNSView(_ nsView: MacGlobalHotKeyRecorderNSView, context: Context) {
        nsView.onKeyDown = onKeyDown
        nsView.isRecording = isRecording
        if isRecording, nsView.window?.firstResponder !== nsView {
            nsView.window?.makeFirstResponder(nsView)
        } else if !isRecording, nsView.window?.firstResponder === nsView {
            nsView.window?.makeFirstResponder(nil)
        }
    }
}

private final class MacGlobalHotKeyEventBox: @unchecked Sendable {
    let event: NSEvent
    init(_ event: NSEvent) { self.event = event }
}

private final class MacGlobalHotKeyRecorderNSView: NSView {
    var onKeyDown: ((NSEvent) -> Void)?
    var isRecording = false {
        didSet { updateMonitor() }
    }
    nonisolated(unsafe) private var monitor: Any?

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    override var acceptsFirstResponder: Bool { isRecording }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMonitor()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { removeMonitor() }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording else { return super.performKeyEquivalent(with: event) }
        guard !event.isARepeat else { return true }
        onKeyDown?(event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else { super.keyDown(with: event); return }
        guard !event.isARepeat else { return }
        onKeyDown?(event)
    }

    private func updateMonitor() {
        guard isRecording, window != nil else { removeMonitor(); return }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let box = MacGlobalHotKeyEventBox(event)
            let result: MacGlobalHotKeyEventBox? = MainActor.assumeIsolated {
                guard let self, self.isRecording, let hostWindow = self.window else { return box }
                let targetWindow = box.event.window ?? NSApp?.keyWindow
                guard targetWindow === hostWindow else { return box }
                if !box.event.isARepeat { self.onKeyDown?(box.event) }
                return nil
            }
            return result?.event
        }
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
#endif
