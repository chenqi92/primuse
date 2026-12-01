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
        didSet { synchronizeRegistrations() }
    }
    var failedActions: Set<MacGlobalHotKeyAction>
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let syncsWithCloud: Bool
    @ObservationIgnored private let registrar: any MacGlobalHotKeyRegistrar
    @ObservationIgnored private let performAction: @MainActor (MacGlobalHotKeyAction) -> Void
    @ObservationIgnored private var isStarted: Bool
    @ObservationIgnored private var lastNonZeroVolume: Float

    init(
        defaults: UserDefaults = .standard,
        syncsWithCloud: Bool = true,
        registrar: (any MacGlobalHotKeyRegistrar)? = nil,
        performAction: (@MainActor (MacGlobalHotKeyAction) -> Void)? = nil
    ) {
        let initial = MacGlobalHotKeyPolicy.decode(
            defaults.data(forKey: MacGlobalHotKeyPolicy.storageKey)
        )
        self.defaults = defaults
        self.syncsWithCloud = syncsWithCloud
        self.registrar = registrar ?? CarbonGlobalHotKeyRegistrar()
        self.performAction = performAction ?? { action in
            MacGlobalHotKeyController.defaultPerform(action)
        }
        self.isEnabled = initial.isEnabled
        self.bindings = initial.bindings
        self.recordingAction = nil
        self.failedActions = []
        self.isStarted = false
        self.lastNonZeroVolume = 0.5

        self.registrar.onHotKeyPressed = { [weak self] identifier in
            self?.handlePressed(identifier: identifier)
        }
        if syncsWithCloud {
            CloudKVSSync.shared.register(key: MacGlobalHotKeyPolicy.storageKey) { [weak self] in
                self?.reloadFromDefaults()
            }
        }
    }

    deinit {}
}

extension MacGlobalHotKeyController {
    static let shared = MacGlobalHotKeyController()

    func start() {
        isStarted = true
        synchronizeRegistrations()
    }

    func stop() {
        isStarted = false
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

    func reloadFromDefaults() {
        let decoded = MacGlobalHotKeyPolicy.decode(
            defaults.data(forKey: MacGlobalHotKeyPolicy.storageKey)
        )
        let changed = isEnabled != decoded.isEnabled || bindings != decoded.bindings
        if changed {
            isEnabled = decoded.isEnabled
            bindings = decoded.bindings
            synchronizeRegistrations()
        }
    }

    func synchronizeRegistrations() {
        registrar.unregisterAll()
        var failures: Set<MacGlobalHotKeyAction> = []
        guard isStarted, isEnabled, recordingAction == nil else {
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

    private func handlePressed(identifier: UInt32) {
        guard isEnabled, recordingAction == nil,
              let action = MacGlobalHotKeyAction.from(hotKeyIdentifier: identifier) else { return }
        performAction(action)
    }

    private func persist() {
        let configuration = MacGlobalHotKeyConfiguration(isEnabled: isEnabled, bindings: bindings)
        defaults.set(
            MacGlobalHotKeyPolicy.encode(configuration),
            forKey: MacGlobalHotKeyPolicy.storageKey
        )
        if syncsWithCloud {
            CloudKVSSync.shared.markChanged(key: MacGlobalHotKeyPolicy.storageKey)
        }
    }

    private func toggleMute(on player: AudioPlayerService) {
        let current = player.audioEngine.userVolume
        if current > 0.0001 {
            lastNonZeroVolume = current
            player.setPlaybackVolume(0)
        } else {
            let restored = lastNonZeroVolume > 0.0001 ? lastNonZeroVolume : 0.5
            player.setPlaybackVolume(restored)
        }
    }

    private static func defaultPerform(_ action: MacGlobalHotKeyAction) {
        let services = AppServices.shared
        switch action {
        case .playPause:
            services.playerService.togglePlayPause()
        case .nextTrack:
            Task { await services.playerService.next() }
        case .previousTrack:
            Task { await services.playerService.previous() }
        case .volumeUp:
            services.playerService.setPlaybackVolume(min(
                1,
                services.playerService.audioEngine.userVolume + 0.05
            ))
        case .volumeDown:
            services.playerService.setPlaybackVolume(max(
                0,
                services.playerService.audioEngine.userVolume - 0.05
            ))
        case .toggleMute:
            shared.toggleMute(on: services.playerService)
        case .toggleLike:
            guard let song = services.playerService.currentSong,
                  !services.playerService.isLiveRadio else { return }
            if PodcastPlaybackSong.isEpisode(song) {
                services.playerService.toggleLikeForCurrentPodcastEpisode()
            } else {
                let liked = NowPlayingLibraryActions.isLiked(song, library: services.musicLibrary)
                Task {
                    _ = await NowPlayingLibraryActions().perform(
                        .like(!liked),
                        song: song,
                        library: services.musicLibrary
                    )
                }
            }
        case .showDesktopLyrics:
            PrimuseAppDelegate.shared?.toggleDesktopLyrics()
        case .toggleDesktopLyricsLock:
            let key = "desktopLyricsLocked"
            UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: key), forKey: key)
        case .toggleLyricsIsland:
            PrimuseAppDelegate.shared?.toggleDesktopLyricsIsland()
        case .toggleMenuBarLyrics:
            let key = MacMenuBarController.lyricsEnabledKey
            UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: key), forKey: key)
        case .showMiniPlayer:
            PrimuseAppDelegate.shared?.toggleMiniPlayer()
        case .openMainWindow:
            PrimuseAppDelegate.shared?.openMainWindow()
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
