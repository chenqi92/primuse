import Foundation

/// Platform-independent mirror of MediaPlayer's `MPShuffleType`.
public enum RemoteShuffleType: Int, Equatable, Sendable {
    case off = 0
    case items = 1
    case collections = 2
}

/// Platform-independent mirror of MediaPlayer's `MPRepeatType`.
public enum RemoteRepeatType: Int, Equatable, Sendable {
    case off = 0
    case one = 1
    case all = 2
}

/// Pure availability, conversion, and rate-sanitization rules for MediaRemote
/// shuffle, repeat, and playback-rate commands across CarPlay, Bluetooth AVRCP,
/// Control Center, and macOS Now Playing.
public enum RemoteCommandTransportPolicy {
    /// Supported MediaRemote playback rate steps matching both spoken-word
    /// (`SpokenWordPlaybackRatePolicy`) and Varispeed (`VarispeedPolicy`) bounds.
    public static let supportedPlaybackRates: [Float] = [
        0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0,
    ]

    public static func canChangeShuffleMode(
        hasCurrentItem: Bool,
        isLiveRadio: Bool,
        isSpokenWord: Bool
    ) -> Bool {
        hasCurrentItem && !isLiveRadio && !isSpokenWord
    }

    public static func canChangeRepeatMode(
        hasCurrentItem: Bool,
        isLiveRadio: Bool
    ) -> Bool {
        hasCurrentItem && !isLiveRadio
    }

    public static func canChangePlaybackRate(
        hasCurrentItem: Bool,
        isLiveRadio: Bool,
        isAppleMusicMode: Bool,
        isCastingMode: Bool,
        isSpokenWord: Bool,
        outputAllowsRateAdjustment: Bool
    ) -> Bool {
        guard hasCurrentItem, !isLiveRadio, !isAppleMusicMode, !isCastingMode else {
            return false
        }
        return isSpokenWord || outputAllowsRateAdjustment
    }

    public static func remoteShuffleType(shuffleEnabled: Bool) -> RemoteShuffleType {
        shuffleEnabled ? .items : .off
    }

    public static func shuffleEnabled(for remoteType: RemoteShuffleType) -> Bool {
        remoteType != .off
    }

    public static func remoteRepeatType(for repeatMode: RepeatMode) -> RemoteRepeatType {
        switch repeatMode {
        case .off: return .off
        case .one: return .one
        case .all: return .all
        }
    }

    public static func repeatMode(for remoteType: RemoteRepeatType) -> RepeatMode {
        switch remoteType {
        case .off: return .off
        case .one: return .one
        case .all: return .all
        }
    }

    public static func sanitizedPlaybackRate(
        _ rate: Float,
        isSpokenWord: Bool
    ) -> Float? {
        guard rate.isFinite, rate > 0 else { return nil }
        return isSpokenWord
            ? SpokenWordPlaybackRatePolicy.clamped(rate)
            : VarispeedPolicy.clampedRate(rate)
    }
}
