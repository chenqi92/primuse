import Foundation

public enum IOSKeyboardCommandAction: Hashable, Sendable, CaseIterable {
    case playPause
    case nextTrack
    case previousTrack
    case seekForward
    case seekBackward
    case toggleShuffle
    case cycleRepeatMode
    case toggleLike
    case volumeUp
    case volumeDown
    case focusSearch
    case openSettings
    case selectHome
    case selectLibrary
    case toggleNowPlaying
    case toggleQueue
    case navigateBack
}

public enum IOSKeyboardSeekDirection: Equatable, Sendable {
    case forward
    case backward
}

public enum IOSKeyboardSeekDispatch: Equatable, Sendable {
    case skipSpokenWordForward
    case skipSpokenWordBackward
    case seekMusic(TimeInterval)
    case ignore
}

public indirect enum IOSKeyboardNavigationNode<ID: Equatable & Sendable>: Equatable, Sendable {
    case navigation(
        id: ID,
        canPop: Bool,
        topChild: IOSKeyboardNavigationNode<ID>? = nil,
        presented: IOSKeyboardNavigationNode<ID>? = nil
    )
    case tabBar(
        selectedChild: IOSKeyboardNavigationNode<ID>?,
        otherChildren: [IOSKeyboardNavigationNode<ID>] = [],
        presented: IOSKeyboardNavigationNode<ID>? = nil
    )
    case split(
        visibleChildren: [IOSKeyboardNavigationNode<ID>],
        hiddenChildren: [IOSKeyboardNavigationNode<ID>] = [],
        presented: IOSKeyboardNavigationNode<ID>? = nil
    )
    case container(
        children: [IOSKeyboardNavigationNode<ID>] = [],
        presented: IOSKeyboardNavigationNode<ID>? = nil
    )

    var presentedNode: IOSKeyboardNavigationNode<ID>? {
        switch self {
        case .navigation(_, _, _, let presented),
             .tabBar(_, _, let presented),
             .split(_, _, let presented),
             .container(_, let presented):
            return presented
        }
    }
}

public enum IOSKeyboardPopTarget<ID: Equatable & Sendable>: Equatable, Sendable {
    case pop(ID)
    case blockedByModal
    case none
}

public struct IOSKeyboardRepeatGate: Sendable {
    private var consumedWhileHeld: Set<IOSKeyboardCommandAction> = []

    public init() {}

    public mutating func shouldPerform(
        _ action: IOSKeyboardCommandAction,
        isHardwareKeyHeld: Bool
    ) -> Bool {
        if IOSKeyboardCommandPolicy.allowsRepeat(for: action) {
            return true
        }
        guard isHardwareKeyHeld else {
            consumedWhileHeld.remove(action)
            return true
        }
        return consumedWhileHeld.insert(action).inserted
    }

    public mutating func noteNonModifierKeyReleased() {
        consumedWhileHeld.removeAll()
    }

    public mutating func reset() {
        consumedWhileHeld.removeAll()
    }
}

/// Pure playback and navigation rules shared by iPadOS / iOS external keyboard commands.
public enum IOSKeyboardCommandPolicy {
    public static let seekStepSeconds: TimeInterval = 10
    public static let volumeStep: Float = 0.05

    public static var usesAppCommandsForSpacePlayPause: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    public static func allowsBareSpaceShortcut(isEditingText: Bool) -> Bool {
        !isEditingText
    }

    public static func allowsRepeat(for action: IOSKeyboardCommandAction) -> Bool {
        switch action {
        case .volumeUp, .volumeDown, .seekForward, .seekBackward:
            return true
        case .playPause, .nextTrack, .previousTrack, .toggleShuffle,
             .cycleRepeatMode, .toggleLike, .focusSearch, .openSettings,
             .selectHome, .selectLibrary, .toggleNowPlaying, .toggleQueue,
             .navigateBack:
            return false
        }
    }

    public static func shouldActivateSearchField(searchTabHostsSearchField: Bool) -> Bool {
        !searchTabHostsSearchField
    }

    public static func showsVolumeCommands(applicationVolumeEnabled: Bool) -> Bool {
        applicationVolumeEnabled
    }

    public static func nextKeyboardQueuePresentation(
        isCurrentlyPresented: Bool,
        hasQueueContent: Bool,
        hasOtherPresentedModal: Bool
    ) -> Bool {
        if isCurrentlyPresented {
            return false
        }
        return hasQueueContent && !hasOtherPresentedModal
    }

    public static func seekTarget(
        currentTime: TimeInterval,
        duration: TimeInterval,
        delta: TimeInterval
    ) -> TimeInterval? {
        guard duration > 0, currentTime.isFinite, duration.isFinite, delta.isFinite else {
            return nil
        }
        return min(duration, max(0, currentTime + delta))
    }

    public static func seekDispatch(
        direction: IOSKeyboardSeekDirection,
        hasCurrentSong: Bool,
        isLiveRadio: Bool,
        isSpokenWord: Bool,
        currentTime: TimeInterval,
        duration: TimeInterval
    ) -> IOSKeyboardSeekDispatch {
        guard hasCurrentSong, !isLiveRadio else { return .ignore }
        if isSpokenWord {
            return direction == .forward ? .skipSpokenWordForward : .skipSpokenWordBackward
        }
        let delta = direction == .forward ? seekStepSeconds : -seekStepSeconds
        guard let target = seekTarget(currentTime: currentTime, duration: duration, delta: delta) else {
            return .ignore
        }
        return .seekMusic(target)
    }

    public static func nextRepeatMode(from mode: RepeatMode) -> RepeatMode {
        switch mode {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }

    public static func adjustedVolume(
        current: Float,
        delta: Float,
        applicationVolumeEnabled: Bool
    ) -> Float? {
        guard applicationVolumeEnabled, current.isFinite, delta.isFinite else { return nil }
        let clamped = min(1, max(0, current + delta))
        guard abs(clamped - current) > 0.0001 else { return nil }
        return clamped
    }

    public static func canToggleLike(hasCurrentSong: Bool, isLiveRadio: Bool) -> Bool {
        hasCurrentSong && !isLiveRadio
    }

    public static func popTarget<ID: Equatable & Sendable>(
        in node: IOSKeyboardNavigationNode<ID>
    ) -> IOSKeyboardPopTarget<ID> {
        if let presented = node.presentedNode {
            switch popTarget(in: presented) {
            case .pop(let id):
                return .pop(id)
            case .blockedByModal, .none:
                return .blockedByModal
            }
        }

        switch node {
        case .tabBar(let selectedChild, _, _):
            guard let selectedChild else { return .none }
            return popTarget(in: selectedChild)

        case .split(let visibleChildren, _, _):
            for child in visibleChildren {
                switch popTarget(in: child) {
                case .pop(let id):
                    return .pop(id)
                case .blockedByModal:
                    return .blockedByModal
                case .none:
                    continue
                }
            }
            return .none

        case .navigation(let id, let canPop, let topChild, _):
            if let topChild {
                switch popTarget(in: topChild) {
                case .pop(let nestedID):
                    return .pop(nestedID)
                case .blockedByModal:
                    return .blockedByModal
                case .none:
                    break
                }
            }
            return canPop ? .pop(id) : .none

        case .container(let children, _):
            for child in children.reversed() {
                switch popTarget(in: child) {
                case .pop(let id):
                    return .pop(id)
                case .blockedByModal:
                    return .blockedByModal
                case .none:
                    continue
                }
            }
            return .none
        }
    }

    public static func modalDepth<ID: Equatable & Sendable>(
        in node: IOSKeyboardNavigationNode<ID>
    ) -> Int {
        if let presented = node.presentedNode {
            return 1 + modalDepth(in: presented)
        }
        switch node {
        case .tabBar(let selectedChild, _, _):
            return selectedChild.map(modalDepth(in:)) ?? 0
        case .split(let visibleChildren, _, _):
            return visibleChildren.map(modalDepth(in:)).max() ?? 0
        case .navigation(_, _, let topChild, _):
            return topChild.map(modalDepth(in:)) ?? 0
        case .container(let children, _):
            return children.map(modalDepth(in:)).max() ?? 0
        }
    }

    public static func hasActiveModal<ID: Equatable & Sendable>(
        in node: IOSKeyboardNavigationNode<ID>
    ) -> Bool {
        modalDepth(in: node) > 0
    }
}
