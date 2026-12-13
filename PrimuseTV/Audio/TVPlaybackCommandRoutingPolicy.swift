#if os(tvOS)
enum TVPlaybackInput: CaseIterable, Equatable, Sendable {
    case direction, focusChanged, menu, modalDismissed, systemPlay, systemPause, systemToggle
}

enum TVPlaybackRoutingAction: Equatable, Sendable {
    case none, resume, pause, toggle
}

enum TVPlaybackCommandOwner: Equatable, Sendable {
    case swiftUIForeground, mediaRemoteCommandCenter
}

enum TVPlaybackCommandRoutingPolicy {
    static let foregroundOwner: TVPlaybackCommandOwner = .swiftUIForeground
    static let externalOwner: TVPlaybackCommandOwner = .mediaRemoteCommandCenter

    static func action(for input: TVPlaybackInput) -> TVPlaybackRoutingAction {
        switch input {
        case .systemPlay: return .resume
        case .systemPause: return .pause
        case .systemToggle: return .toggle
        case .direction, .focusChanged, .menu, .modalDismissed: return .none
        }
    }
}
#endif
