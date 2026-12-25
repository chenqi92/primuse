#if os(macOS)
import AppKit
import Foundation
import PrimuseKit
import SwiftUI

/// Zero-size song observer so track changes refresh macOS desktop widget snapshots
/// without invalidating `PrimuseApp`'s root `WindowGroup` scene body.
struct MacWidgetSnapshotSongObserver: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(SourcesStore.self) private var sources
    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .task(id: player.currentSong?.id) {
                MacWidgetDataPublisher.publishAll(
                    player: player,
                    sources: sources,
                    sourceManager: sourceManager
                )
            }
    }
}

/// Queues main-window commands while the main window is closed or not yet attached
/// to `MacContentView`, then drains them deterministically on attach instead of
/// relying on a blind post-open sleep.
@MainActor
final class MacMainWindowCommandQueue {
    static let shared = MacMainWindowCommandQueue()

    enum Command {
        case notification(name: Notification.Name, object: Any?)
        case toggleFullScreenPlayer
    }

    private weak var attachedWindow: NSWindow?
    private var pending: [Command] = []
    private var drainScheduled = false
    private let postNotification: @MainActor (Notification.Name, Any?) -> Void
    private let onToggleFullScreenPlayer: @MainActor () -> Void
    private let scheduleDrain: @MainActor (@escaping @MainActor () -> Void) -> Void
    nonisolated(unsafe) private var closeObserver: NSObjectProtocol?

    init(
        notificationCenter: NotificationCenter = .default,
        postNotification: @escaping @MainActor (Notification.Name, Any?) -> Void = { name, object in
            NotificationCenter.default.post(name: name, object: object)
        },
        onToggleFullScreenPlayer: @escaping @MainActor () -> Void = {
            PrimuseAppDelegate.shared?.toggleFullScreenPlayer()
        },
        scheduleDrain: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { work() }
            }
        }
    ) {
        self.postNotification = postNotification
        self.onToggleFullScreenPlayer = onToggleFullScreenPlayer
        self.scheduleDrain = scheduleDrain
        self.closeObserver = notificationCenter.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let closingWindow = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, let closingWindow, self.attachedWindow === closingWindow else { return }
                self.attachedWindow = nil
            }
        }
    }

    deinit {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
    }

    var pendingCount: Int { pending.count }

    func isAttached(to window: NSWindow) -> Bool {
        attachedWindow === window
    }

    func attach(window: NSWindow) {
        attachedWindow = window
        scheduleDrainIfNeeded(for: window)
    }

    func detach(window: NSWindow?) {
        if let window {
            guard attachedWindow === window else { return }
            attachedWindow = nil
        } else {
            attachedWindow = nil
        }
    }

    func dispatchOrEnqueue(name: Notification.Name, object: Any? = nil, for window: NSWindow) {
        if attachedWindow === window && pending.isEmpty {
            postNotification(name, object)
            return
        }
        enqueue(name: name, object: object)
        if attachedWindow === window {
            scheduleDrainIfNeeded(for: window)
        }
    }

    func enqueue(name: Notification.Name, object: Any? = nil) {
        appendCoalesced(.notification(name: name, object: object))
    }

    func enqueueToggleFullScreenPlayer() {
        appendCoalesced(.toggleFullScreenPlayer)
    }

    private func appendCoalesced(_ command: Command) {
        if pending.contains(where: { Self.commandsMatch($0, command) }) {
            return
        }
        pending.append(command)
    }

    private func scheduleDrainIfNeeded(for window: NSWindow) {
        guard !pending.isEmpty, !drainScheduled else { return }
        drainScheduled = true
        scheduleDrain { [weak self, weak window] in
            guard let self else { return }
            self.drainScheduled = false
            guard let window, self.attachedWindow === window else { return }
            let commands = self.pending
            self.pending.removeAll()
            for command in commands {
                switch command {
                case .notification(let name, let object):
                    self.postNotification(name, object)
                case .toggleFullScreenPlayer:
                    self.onToggleFullScreenPlayer()
                }
            }
        }
    }

    private static func commandsMatch(_ lhs: Command, _ rhs: Command) -> Bool {
        switch (lhs, rhs) {
        case (.toggleFullScreenPlayer, .toggleFullScreenPlayer):
            return true
        case (.notification(let lhsName, let lhsObject), .notification(let rhsName, let rhsObject)):
            guard lhsName == rhsName else { return false }
            if lhsObject == nil && rhsObject == nil { return true }
            if let lhsString = lhsObject as? String, let rhsString = rhsObject as? String {
                return lhsString == rhsString
            }
            return false
        default:
            return false
        }
    }
}

extension PrimuseAppDelegate {
    @MainActor
    func seekCurrentTrack(by delta: TimeInterval) {
        let player = AppServices.shared.playerService
        guard player.duration > 0 else { return }
        let target = min(player.duration, max(0, player.interpolatedTime() + delta))
        player.seek(to: target)
    }

    @MainActor
    func toggleLikeForCurrentSong() {
        let services = AppServices.shared
        let player = services.playerService
        guard let song = player.currentSong, !player.isLiveRadio else { return }
        if PodcastPlaybackSong.isEpisode(song) {
            player.toggleLikeForCurrentPodcastEpisode()
            return
        }
        let liked = NowPlayingLibraryActions.isLiked(song, library: services.musicLibrary)
        Task {
            _ = await NowPlayingLibraryActions().perform(.like(!liked), song: song, library: services.musicLibrary)
        }
    }

    @MainActor
    func performMenuKeyboardShortcut(_ action: MacKeyboardShortcutAction) {
        let window = NSApp?.currentEvent?.window ?? NSApp?.keyWindow
        guard Self.canHandleMenuKeyEquivalent(for: action, in: window) else { return }
        performKeyboardShortcut(action)
    }

    @MainActor
    static func canHandleMenuKeyEquivalent(
        for action: MacKeyboardShortcutAction? = nil,
        in window: NSWindow? = NSApp?.keyWindow
    ) -> Bool {
        guard NSApp?.currentEvent?.type == .keyDown else { return true }
        let shortcutStore = MacKeyboardShortcutStore.shared
        let isEditingText = MacKeyboardShortcutStore.isEditingText(in: window)
        let isEligibleWindow = acceptsKeyboardShortcut(in: window)
        let isRecording = shortcutStore.isRecordingShortcut
        if let action {
            let shortcut = shortcutStore.shortcut(for: action) ?? action.defaultShortcut
            return MacKeyboardShortcutPolicy.shouldHandleAction(
                action,
                shortcut: shortcut,
                isEditingText: isEditingText,
                isEligibleWindow: isEligibleWindow,
                allowsAppLevelWindowShortcuts: acceptsAppLevelWindowShortcut(in: window),
                isRecordingShortcut: isRecording
            ) || MacKeyboardShortcutStore.allowsDuringTextEditing(
                action: action,
                shortcut: shortcut,
                isEligibleWindow: isEligibleWindow,
                isRecordingShortcut: isRecording
            )
        }
        return MacKeyboardShortcutPolicy.shouldHandleEvent(
            isEditingText: isEditingText,
            isEligibleWindow: isEligibleWindow,
            isRecordingShortcut: isRecording
        )
    }

    @MainActor
    static func acceptsKeyboardShortcut(in window: NSWindow?) -> Bool {
        guard let window,
              NSApp?.modalWindow == nil,
              window.sheetParent == nil,
              window.attachedSheet == nil else {
            return false
        }
        if isMainAppWindow(window) { return true }
        if PrimuseAppDelegate.shared?.menuBar?.ownsKeyboardShortcutWindow(window) == true { return true }
        return window.frameAutosaveName == "PrimuseMiniPlayer"
            || window.frameAutosaveName == DesktopLyricsWindowController.frameAutosaveName
    }

    /// App-level window/surface actions (such as `⌘0`, `⇧⌘M`, `⌘L`, `⌃⌘F`, `⌥⌘E`) remain
    /// usable when the main window is closed or the Settings window is focused, provided
    /// no modal dialog or sheet is blocking input.
    @MainActor
    static func acceptsAppLevelWindowShortcut(in window: NSWindow?) -> Bool {
        guard NSApp?.modalWindow == nil else { return false }
        guard let window else { return true }
        guard window.sheetParent == nil, window.attachedSheet == nil else { return false }
        if acceptsKeyboardShortcut(in: window) { return true }
        return isSettingsWindow(window)
    }

    @MainActor
    static func isSettingsWindow(_ window: NSWindow) -> Bool {
        window.frameAutosaveName == "PrimuseSettings"
            || window.identifier?.rawValue == "com_apple_SwiftUI_Settings_window"
    }

    @MainActor
    func setPlaybackBarMode(_ mode: MacPlaybackBarMode) {
        let placement = MacPlaybackBarPlacement.shared
        switch mode {
        case .docked, .floating:
            placement.set(mode)
            openMainWindow()
        case .desktopLyrics:
            if let window = mainAppWindow() {
                placement.set(.desktopLyrics, from: window)
            } else {
                desktopLyrics?.show(notifyUser: false)
            }
        case .hidden:
            placement.set(.hidden)
        }
    }

    @MainActor
    func reloadFloatingSurfacesAfterOfflineImport() {
        MacPlaybackBarPlacement.shared.reloadFromDefaults()
        desktopLyrics?.syncVisibilityFromDefaults()
        miniPlayer?.syncVisibilityFromDefaults()
        menuBar?.reloadFromDefaults()
    }
}
#endif
