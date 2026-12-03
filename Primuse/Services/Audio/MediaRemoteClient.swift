import Foundation
import MediaPlayer
import PrimuseKit

@MainActor
protocol MediaRemoteControlling: AnyObject {
    var nowPlayingInfo: [String: Any]? { get set }
    var playbackState: MPNowPlayingPlaybackState { get set }

    func setSupportedPlaybackRates(_ rates: [Float])
    func setSkipIntervals(forward: Int, backward: Int)
    func setSkipCommandsEnabled(forward: Bool, backward: Bool)
    func applyCommandAvailability(_ availability: AudioPlayerService.RemoteCommandAvailability)

    func registerPlayTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus)
    func registerPauseTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus)
    func registerTogglePlayPauseTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus)
    func registerNextTrackTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus)
    func registerPreviousTrackTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus)
    func registerChangePlaybackPositionTarget(_ handler: @escaping @MainActor (TimeInterval) -> MPRemoteCommandHandlerStatus)
    func registerLikeTarget(_ handler: @escaping @MainActor (Bool) -> MPRemoteCommandHandlerStatus)
    func registerChangeShuffleModeTarget(_ handler: @escaping @MainActor (MPShuffleType) -> MPRemoteCommandHandlerStatus)
    func registerChangeRepeatModeTarget(_ handler: @escaping @MainActor (MPRepeatType) -> MPRemoteCommandHandlerStatus)
    func registerChangePlaybackRateTarget(_ handler: @escaping @MainActor (Float) -> MPRemoteCommandHandlerStatus)
    func registerSkipForwardTarget(_ handler: @escaping @MainActor (TimeInterval?) -> MPRemoteCommandHandlerStatus)
    func registerSkipBackwardTarget(_ handler: @escaping @MainActor (TimeInterval?) -> MPRemoteCommandHandlerStatus)
    func removeAllTargets()
}

@MainActor
final class SystemMediaRemoteClient: MediaRemoteControlling {
    private let commandCenter: () -> MPRemoteCommandCenter
    private let nowPlayingCenter: () -> MPNowPlayingInfoCenter
    private var registeredTargets: [(command: MPRemoteCommand, token: Any)] = []

    init(
        commandCenter: @escaping () -> MPRemoteCommandCenter = { .shared() },
        nowPlayingCenter: @escaping () -> MPNowPlayingInfoCenter = { .default() }
    ) {
        self.commandCenter = commandCenter
        self.nowPlayingCenter = nowPlayingCenter
    }

    isolated deinit {
        removeAllTargets()
    }

    var registeredTargetCount: Int {
        registeredTargets.count
    }

    var nowPlayingInfo: [String: Any]? {
        get { nowPlayingCenter().nowPlayingInfo }
        set { nowPlayingCenter().nowPlayingInfo = newValue }
    }

    var playbackState: MPNowPlayingPlaybackState {
        get { nowPlayingCenter().playbackState }
        set { nowPlayingCenter().playbackState = newValue }
    }

    func setSupportedPlaybackRates(_ rates: [Float]) {
        commandCenter().changePlaybackRateCommand.supportedPlaybackRates =
            rates.map { NSNumber(value: $0) }
    }

    func setSkipIntervals(forward: Int, backward: Int) {
        let center = commandCenter()
        let forwardNumber = NSNumber(value: forward)
        let backwardNumber = NSNumber(value: backward)
        if center.skipForwardCommand.preferredIntervals != [forwardNumber] {
            center.skipForwardCommand.preferredIntervals = [forwardNumber]
        }
        if center.skipBackwardCommand.preferredIntervals != [backwardNumber] {
            center.skipBackwardCommand.preferredIntervals = [backwardNumber]
        }
    }

    func setSkipCommandsEnabled(forward: Bool, backward: Bool) {
        let center = commandCenter()
        center.skipForwardCommand.isEnabled = forward
        center.skipBackwardCommand.isEnabled = backward
    }

    func applyCommandAvailability(_ availability: AudioPlayerService.RemoteCommandAvailability) {
        let center = commandCenter()
        center.playCommand.isEnabled = availability.play
        center.pauseCommand.isEnabled = availability.pause
        center.togglePlayPauseCommand.isEnabled = availability.togglePlayPause
        center.changePlaybackPositionCommand.isEnabled = availability.changePlaybackPosition
        center.nextTrackCommand.isEnabled = availability.nextTrack
        center.previousTrackCommand.isEnabled = availability.previousTrack
        center.skipForwardCommand.isEnabled = availability.skipForward
        center.skipBackwardCommand.isEnabled = availability.skipBackward
        center.likeCommand.isEnabled = availability.like
        center.likeCommand.isActive = availability.likeIsActive
        center.changeShuffleModeCommand.isEnabled = availability.changeShuffleMode
        center.changeShuffleModeCommand.currentShuffleType =
            AudioPlayerService.mediaPlayerShuffleType(from: availability.shuffleType)
        center.changeRepeatModeCommand.isEnabled = availability.changeRepeatMode
        center.changeRepeatModeCommand.currentRepeatType =
            AudioPlayerService.mediaPlayerRepeatType(from: availability.repeatType)
        if availability.changePlaybackRate, center.changePlaybackRateCommand.supportedPlaybackRates.isEmpty {
            center.changePlaybackRateCommand.supportedPlaybackRates =
                RemoteCommandTransportPolicy.supportedPlaybackRates.map { NSNumber(value: $0) }
        }
        center.changePlaybackRateCommand.isEnabled = availability.changePlaybackRate
    }

    func registerPlayTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().playCommand) { _ in handler() }
    }

    func registerPauseTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().pauseCommand) { _ in handler() }
    }

    func registerTogglePlayPauseTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().togglePlayPauseCommand) { _ in handler() }
    }

    func registerNextTrackTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().nextTrackCommand) { _ in handler() }
    }

    func registerPreviousTrackTarget(_ handler: @escaping @MainActor () -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().previousTrackCommand) { _ in handler() }
    }

    func registerChangePlaybackPositionTarget(_ handler: @escaping @MainActor (TimeInterval) -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().changePlaybackPositionCommand) { event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            return handler(positionEvent.positionTime)
        }
    }

    func registerLikeTarget(_ handler: @escaping @MainActor (Bool) -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().likeCommand) { event in
            guard let feedbackEvent = event as? MPFeedbackCommandEvent else {
                return .noActionableNowPlayingItem
            }
            return handler(feedbackEvent.isNegative)
        }
    }

    func registerChangeShuffleModeTarget(_ handler: @escaping @MainActor (MPShuffleType) -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().changeShuffleModeCommand) { event in
            guard let shuffleEvent = event as? MPChangeShuffleModeCommandEvent else {
                return .commandFailed
            }
            return handler(shuffleEvent.shuffleType)
        }
    }

    func registerChangeRepeatModeTarget(_ handler: @escaping @MainActor (MPRepeatType) -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().changeRepeatModeCommand) { event in
            guard let repeatEvent = event as? MPChangeRepeatModeCommandEvent else {
                return .commandFailed
            }
            return handler(repeatEvent.repeatType)
        }
    }

    func registerChangePlaybackRateTarget(_ handler: @escaping @MainActor (Float) -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().changePlaybackRateCommand) { event in
            guard let rateEvent = event as? MPChangePlaybackRateCommandEvent else {
                return .commandFailed
            }
            return handler(rateEvent.playbackRate)
        }
    }

    func registerSkipForwardTarget(_ handler: @escaping @MainActor (TimeInterval?) -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().skipForwardCommand) { event in
            handler((event as? MPSkipIntervalCommandEvent)?.interval)
        }
    }

    func registerSkipBackwardTarget(_ handler: @escaping @MainActor (TimeInterval?) -> MPRemoteCommandHandlerStatus) {
        addTarget(to: commandCenter().skipBackwardCommand) { event in
            handler((event as? MPSkipIntervalCommandEvent)?.interval)
        }
    }

    func removeAllTargets() {
        for entry in registeredTargets {
            entry.command.removeTarget(entry.token)
        }
        registeredTargets.removeAll()
    }

    private func addTarget(
        to command: MPRemoteCommand,
        handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) {
        let token = command.addTarget(handler: handler)
        registeredTargets.append((command, token))
    }
}
