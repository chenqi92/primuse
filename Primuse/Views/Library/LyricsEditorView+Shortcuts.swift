import SwiftUI
import PrimuseKit
#if os(macOS)
import AppKit
#endif

extension View {
    @ViewBuilder
    func macLyricsEditorShortcuts(_ editor: LyricsEditorView) -> some View {
        #if os(macOS)
        background {
            LyricsEditorShortcutBridge(onKeyEvent: editor.handleMacShortcutEvent)
        }
        #else
        self
        #endif
    }
}

#if os(macOS)
extension LyricsEditorView {
    @MainActor
    func handleMacShortcutEvent(_ event: NSEvent) -> Bool {
        let shortcut = MacKeyboardShortcut.appKitShortcut(from: event)
        let isEditingText = isTextInputFocusedForShortcuts
            || MacKeyboardShortcutStore.isEditingText(in: event.window ?? NSApp?.keyWindow)
        guard let action = MacLyricsEditorShortcutPolicy.action(
            keyCode: shortcut.keyCode,
            modifiers: shortcut.modifiers,
            characters: shortcut.keyEquivalent,
            isTimingMode: mode == .timing,
            isEditingText: isEditingText,
            isBlocked: hasModalSubpanelForShortcuts
        ) else {
            return false
        }
        performMacShortcutAction(action, isRepeat: event.isARepeat)
        return true
    }

    var hasModalSubpanelForShortcuts: Bool {
        Self.hasModalSubpanelForShortcuts(
            showSourceEditor: showSourceEditor,
            showShiftPanel: showShiftPanel,
            hasPasteDraft: pasteDraft != nil,
            hasAlignmentDraft: alignmentDraft != nil,
            showsTranscriptionOptions: showsTranscriptionOptions,
            isTranscribingAudio: isTranscribingAudio,
            versionBusy: versionBusy,
            showTimingRepair: showTimingRepair,
            showUnstampedWarning: showUnstampedWarning,
            showClearConfirm: showClearConfirm
        )
    }

    var isTextInputFocusedForShortcuts: Bool {
        Self.isTextInputFocusedForShortcuts(
            hasFocusedLine: focusedLine != nil,
            hasFocusedTranslationLine: focusedTranslationLine != nil,
            hasFocusedRomanizationLine: focusedRomanizationLine != nil,
            hasFocusedSyllable: focusedSyllable != nil,
            liveDraftFocused: liveDraftFocused
        )
    }

    static func hasModalSubpanelForShortcuts(
        showSourceEditor: Bool = false,
        showShiftPanel: Bool = false,
        hasPasteDraft: Bool = false,
        hasAlignmentDraft: Bool = false,
        showsTranscriptionOptions: Bool = false,
        isTranscribingAudio: Bool = false,
        versionBusy: Bool = false,
        showTimingRepair: Bool = false,
        showUnstampedWarning: Bool = false,
        showClearConfirm: Bool = false
    ) -> Bool {
        showSourceEditor
            || showShiftPanel
            || hasPasteDraft
            || hasAlignmentDraft
            || showsTranscriptionOptions
            || isTranscribingAudio
            || versionBusy
            || showTimingRepair
            || showUnstampedWarning
            || showClearConfirm
    }

    static func isTextInputFocusedForShortcuts(
        hasFocusedLine: Bool = false,
        hasFocusedTranslationLine: Bool = false,
        hasFocusedRomanizationLine: Bool = false,
        hasFocusedSyllable: Bool = false,
        liveDraftFocused: Bool = false
    ) -> Bool {
        hasFocusedLine
            || hasFocusedTranslationLine
            || hasFocusedRomanizationLine
            || hasFocusedSyllable
            || liveDraftFocused
    }

    @MainActor
    private func performMacShortcutAction(
        _ action: MacLyricsEditorShortcutPolicy.Action,
        isRepeat: Bool
    ) {
        switch action {
        case .togglePlayPause:
            guard !isRepeat else { return }
            if isLinkedToPlayback || player.currentSong != nil {
                player.togglePlayPause()
            }
        case .seekBackward:
            guard !isRepeat else { return }
            seekPlaybackForShortcut(by: -3)
        case .seekForward:
            guard !isRepeat else { return }
            seekPlaybackForShortcut(by: 3)
        case .stampCurrentUnit:
            guard !isRepeat else { return }
            stampTimingUnit()
        case .previousUnit:
            selectPreviousTimingUnit()
        case .nextUnit:
            selectNextTimingUnit()
        case .nudgeEarlier:
            nudgeTimingUnit(by: -0.1)
        case .nudgeLater:
            nudgeTimingUnit(by: 0.1)
        case .undoTiming:
            guard !isRepeat else { return }
            undoTimingChange()
        case .redoTiming:
            guard !isRepeat else { return }
            redoTimingChange()
        case .save:
            guard !isRepeat else { return }
            requestReplacingCommit()
        }
    }

    @MainActor
    private func seekPlaybackForShortcut(by delta: TimeInterval) {
        guard isLinkedToPlayback, player.duration > 0 else { return }
        let target = min(player.duration, max(0, player.interpolatedTime() + delta))
        player.seek(to: target)
    }
}

private final class LyricsEditorEventBox: @unchecked Sendable {
    let event: NSEvent
    init(_ event: NSEvent) { self.event = event }
}

private struct LyricsEditorShortcutBridge: NSViewRepresentable {
    let onKeyEvent: @MainActor (NSEvent) -> Bool

    func makeNSView(context: Context) -> LyricsEditorShortcutMonitorView {
        let view = LyricsEditorShortcutMonitorView()
        view.onKeyEvent = onKeyEvent
        return view
    }

    func updateNSView(_ nsView: LyricsEditorShortcutMonitorView, context: Context) {
        nsView.onKeyEvent = onKeyEvent
    }
}

private final class LyricsEditorShortcutMonitorView: NSView {
    var onKeyEvent: (@MainActor (NSEvent) -> Bool)?
    nonisolated(unsafe) private var monitor: Any?

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installMonitorIfNeeded()
        } else {
            removeMonitor()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            removeMonitor()
        }
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let box = LyricsEditorEventBox(event)
            let output: LyricsEditorEventBox? = MainActor.assumeIsolated {
                guard let self, let hostWindow = self.window else { return box }
                let targetWindow = box.event.window ?? NSApp?.keyWindow
                guard targetWindow === hostWindow else { return box }
                return self.onKeyEvent?(box.event) == true ? nil : box
            }
            return output?.event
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
