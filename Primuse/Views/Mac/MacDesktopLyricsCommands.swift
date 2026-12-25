#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

enum MacPlaybackBarMenuController {
    static let lastInWindowModeKey = "primuse.mac.playbackBar.lastInWindowMode"
    static let orderedModes: [MacPlaybackBarMode] = [.docked, .floating, .desktopLyrics, .hidden]

    @MainActor
    static func rememberedInWindowMode(defaults: UserDefaults = .standard) -> MacPlaybackBarMode {
        if let raw = defaults.object(forKey: lastInWindowModeKey) as? Int,
           let mode = MacPlaybackBarMode(rawValue: raw),
           mode.isInWindow {
            return mode
        }
        return .docked
    }

    @MainActor
    static func rememberInWindowMode(_ mode: MacPlaybackBarMode, defaults: UserDefaults = .standard) {
        guard mode.isInWindow else { return }
        defaults.set(mode.rawValue, forKey: lastInWindowModeKey)
    }

    @MainActor
    static func select(
        _ mode: MacPlaybackBarMode,
        currentMode: MacPlaybackBarMode = MacPlaybackBarPlacement.shared.mode,
        defaults: UserDefaults = .standard,
        applyMode: @MainActor (MacPlaybackBarMode) -> Void = defaultApplyMode
    ) {
        if mode.isInWindow {
            rememberInWindowMode(mode, defaults: defaults)
        } else if currentMode.isInWindow {
            rememberInWindowMode(currentMode, defaults: defaults)
        }
        applyMode(mode)
    }

    @MainActor
    static func toggleVisibility(
        currentMode: MacPlaybackBarMode = MacPlaybackBarPlacement.shared.mode,
        defaults: UserDefaults = .standard,
        applyMode: @MainActor (MacPlaybackBarMode) -> Void = defaultApplyMode
    ) {
        if currentMode.isInWindow {
            rememberInWindowMode(currentMode, defaults: defaults)
            applyMode(.hidden)
        } else {
            applyMode(rememberedInWindowMode(defaults: defaults))
        }
    }

    @MainActor
    private static func defaultApplyMode(_ mode: MacPlaybackBarMode) {
        if let delegate = PrimuseAppDelegate.shared {
            delegate.setPlaybackBarMode(mode)
        } else {
            MacPlaybackBarPlacement.shared.set(mode)
        }
    }
}

struct MacDesktopLyricsCommands: Commands {
    @AppStorage(MacLyricsVisibilityPreferences.desktopKey)
    private var keepsDesktopLyricsVisible = false
    @AppStorage("desktopLyricsLocked")
    private var desktopLyricsLocked = false
    @AppStorage(DesktopLyricsInteraction.clickThroughKey)
    private var desktopLyricsClickThrough = false
    @AppStorage(MacLyricsVisibilityPreferences.islandKey)
    private var desktopLyricsIslandVisible = false
    @AppStorage(MacMenuBarController.lyricsEnabledKey)
    private var menuBarLyricsEnabled = false
    @State private var shortcutStore = MacKeyboardShortcutStore.shared

    var body: some Commands {
        let placement = MacPlaybackBarPlacement.shared
        let desktopLyricsVisible = keepsDesktopLyricsVisible || placement.mode == .desktopLyrics
        CommandGroup(replacing: .sidebar) {
            Button("sidebar_toggle") {
                PrimuseAppDelegate.shared?.postToMainWindow(.primuseToggleSidebar)
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
        }
        CommandGroup(after: .toolbar) {
            Button(desktopLyricsVisible ? "hide_desktop_lyrics" : "show_desktop_lyrics") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.showDesktopLyrics)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .showDesktopLyrics))

            Menu("playback_bar_position") {
                ForEach(MacPlaybackBarMenuController.orderedModes, id: \.rawValue) { mode in
                    Toggle(
                        mode.menuTitle,
                        isOn: Binding(
                            snapshot: placement.mode == mode,
                            set: { isSelected in
                                guard isSelected else { return }
                                MacPlaybackBarMenuController.select(mode, currentMode: placement.mode)
                            }
                        )
                    )
                }
            }

            Button(placement.mode.isInWindow ? "playback_bar_hide" : "playback_bar_show") {
                MacPlaybackBarMenuController.toggleVisibility(currentMode: placement.mode)
            }

            Toggle("lock_desktop_lyrics", isOn: shortcutStore.menuToggleBinding(
                action: .toggleDesktopLyricsLock,
                get: { desktopLyricsLocked },
                set: { desktopLyricsLocked = $0 }
            ))
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleDesktopLyricsLock))

            Toggle("desktop_lyrics_click_through", isOn: $desktopLyricsClickThrough)

            Toggle("desktop_lyrics_island", isOn: shortcutStore.menuToggleBinding(
                action: .toggleLyricsIsland,
                get: { desktopLyricsIslandVisible },
                set: { visible in
                    if visible != desktopLyricsIslandVisible {
                        PrimuseAppDelegate.shared?.toggleDesktopLyricsIsland()
                    }
                }
            ))
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleLyricsIsland))

            Toggle("menu_bar_lyrics", isOn: shortcutStore.menuToggleBinding(
                action: .toggleMenuBarLyrics,
                get: { menuBarLyricsEnabled },
                set: { menuBarLyricsEnabled = $0 }
            ))
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleMenuBarLyrics))

            Divider()

            Button("mini_player") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.showMiniPlayer)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .showMiniPlayer))

            Button("keyboard_shortcut_toggle_queue") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.toggleQueuePanel)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleQueuePanel))

            Button("keyboard_shortcut_toggle_now_playing") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.toggleNowPlaying)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleNowPlaying))

            Button("full_screen_player") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.toggleFullScreenPlayer)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .toggleFullScreenPlayer))

            Button("open_main_window") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.openMainWindow)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .openMainWindow))

            Divider()

            Button("search_title") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.focusSearch)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .focusSearch))

            Button("keyboard_shortcut_navigate_back") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.navigateBack)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .navigateBack))

            Button("keyboard_shortcut_navigate_forward") {
                PrimuseAppDelegate.shared?.performMenuKeyboardShortcut(.navigateForward)
            }
            .keyboardShortcut(shortcutStore.menuKeyboardShortcut(for: .navigateForward))

            Divider()

            Button("server_refresh_menu_item") {
                Task {
                    await AppServices.shared.serverCatalogAutoRefresh
                        .refreshNow(reportsNothingToCheck: true)
                }
            }
            .keyboardShortcut("r", modifiers: .command)

            Divider()

            Button("library_recommendations_title") {
                PrimuseAppDelegate.shared?.postToMainWindow(.primuseToggleRecommendationsPanel)
            }
            Button("stats_title") {
                PrimuseAppDelegate.shared?.postToMainWindow(.primuseOpenListeningStats)
            }
        }
    }
}
#endif
