#if os(tvOS)
import Foundation
import PrimuseKit

struct TVServerPlaybackFeedback: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case nowPlaying
        case scrobble
    }

    let id: UUID
    let song: Song
    let kind: Kind
    let occurredAt: Date
}
#endif
