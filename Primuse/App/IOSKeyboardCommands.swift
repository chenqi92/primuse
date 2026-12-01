#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// Hardware keyboard commands for iPadOS and iOS. SwiftUI exposes these automatically in the
/// native iPadOS Command-hold discoverability HUD while letting active text inputs handle typing.
struct IOSKeyboardCommands: Commands {
    var body: some Commands {
        CommandMenu("playback_menu") {
            Button("play_pause") {
                IOSKeyboardCommandDispatcher.performPlayPause()
            }
            .keyboardShortcut(.space, modifiers: [])

            Button("next_song") {
                IOSKeyboardCommandDispatcher.performNextTrack()
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)

            Button("previous_song") {
                IOSKeyboardCommandDispatcher.performPreviousTrack()
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)

            Button("ios_keyboard_seek_forward") {
                IOSKeyboardCommandDispatcher.performSeek(by: IOSKeyboardCommandPolicy.seekStepSeconds)
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])

            Button("ios_keyboard_seek_backward") {
                IOSKeyboardCommandDispatcher.performSeek(by: -IOSKeyboardCommandPolicy.seekStepSeconds)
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
                IOSKeyboardCommandDispatcher.performToggleLike()
            }
            .keyboardShortcut("l", modifiers: .command)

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

        CommandMenu("ios_keyboard_navigation_menu") {
            Button("search_title") {
                NotificationCenter.default.post(name: .primuseIOSFocusSearch, object: nil)
            }
            .keyboardShortcut("f", modifiers: .command)

            Button("home_title") {
                NotificationCenter.default.post(name: .primuseIOSSelectTab, object: 0)
            }
            .keyboardShortcut("1", modifiers: .command)

            Button("library_title") {
                NotificationCenter.default.post(name: .primuseIOSSelectTab, object: 1)
            }
            .keyboardShortcut("2", modifiers: .command)

            Button("settings_title") {
                NotificationCenter.default.post(name: .primuseIOSOpenSettings, object: nil)
            }
            .keyboardShortcut(",", modifiers: .command)

            Divider()

            Button("ios_keyboard_toggle_now_playing") {
                NotificationCenter.default.post(name: .primuseIOSToggleNowPlaying, object: nil)
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])

            Button("ios_keyboard_toggle_queue") {
                NotificationCenter.default.post(name: .primuseIOSToggleQueue, object: nil)
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])

            Button("ios_keyboard_navigate_back") {
                NotificationCenter.default.post(name: .primuseIOSNavigateBack, object: nil)
            }
            .keyboardShortcut("[", modifiers: .command)
        }
    }
}

@MainActor
enum IOSKeyboardCommandDispatcher {
    static func performPlayPause() {
        guard !hasActiveTextInput() else { return }
        AppServices.shared.playerService.togglePlayPause()
    }

    static func performNextTrack() {
        Task { await AppServices.shared.playerService.next() }
    }

    static func performPreviousTrack() {
        Task { await AppServices.shared.playerService.previous() }
    }

    static func performSeek(by delta: TimeInterval) {
        let player = AppServices.shared.playerService
        guard let target = IOSKeyboardCommandPolicy.seekTarget(
            currentTime: player.interpolatedTime(),
            duration: player.duration,
            delta: delta
        ) else { return }
        player.seek(to: target)
    }

    static func performToggleShuffle() {
        AppServices.shared.playerService.shuffleEnabled.toggle()
    }

    static func performCycleRepeatMode() {
        let player = AppServices.shared.playerService
        player.repeatMode = IOSKeyboardCommandPolicy.nextRepeatMode(from: player.repeatMode)
    }

    static func performToggleLike() {
        let services = AppServices.shared
        let player = services.playerService
        guard IOSKeyboardCommandPolicy.canToggleLike(
            hasCurrentSong: player.currentSong != nil,
            isLiveRadio: player.isLiveRadio
        ), let song = player.currentSong else { return }
        if PodcastPlaybackSong.isEpisode(song) {
            player.toggleLikeForCurrentPodcastEpisode()
            return
        }
        let liked = NowPlayingLibraryActions.isLiked(song, library: services.musicLibrary)
        Task {
            _ = await NowPlayingLibraryActions().perform(
                .like(!liked),
                song: song,
                library: services.musicLibrary
            )
        }
    }

    static func performAdjustVolume(by delta: Float) {
        let player = AppServices.shared.playerService
        let engine = player.audioEngine
        guard let next = IOSKeyboardCommandPolicy.adjustedVolume(
            current: engine.userVolume,
            delta: delta,
            applicationVolumeEnabled: engine.applicationVolumeEnabled
        ) else { return }
        player.setPlaybackVolume(next)
    }

    private static func hasActiveTextInput() -> Bool {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        for window in windows where window.isKeyWindow {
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

extension Notification.Name {
    static let primuseIOSFocusSearch = Notification.Name("primuse.ios.keyboard.focusSearch")
    static let primuseIOSOpenSettings = Notification.Name("primuse.ios.keyboard.openSettings")
    static let primuseIOSSelectTab = Notification.Name("primuse.ios.keyboard.selectTab")
    static let primuseIOSToggleNowPlaying = Notification.Name("primuse.ios.keyboard.toggleNowPlaying")
    static let primuseIOSToggleQueue = Notification.Name("primuse.ios.keyboard.toggleQueue")
    static let primuseIOSNavigateBack = Notification.Name("primuse.ios.keyboard.navigateBack")
}
#endif
