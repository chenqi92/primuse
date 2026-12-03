import PrimuseKit

enum TVSourcePostSaveDestination: Equatable, Sendable {
    case sources
    case scan
}

enum TVSourceSaveContinuationPolicy {
    static func destination(
        isNewSource: Bool,
        type: MusicSourceType
    ) -> TVSourcePostSaveDestination {
        isNewSource && TVStore.canBuildLibraryOnTV(type)
            ? .scan
            : .sources
    }
}
