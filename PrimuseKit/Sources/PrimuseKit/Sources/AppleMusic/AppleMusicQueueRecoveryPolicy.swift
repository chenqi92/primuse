import Foundation

/// Recovery rules for MusicKit queue startup. `MPMusicPlayerControllerErrorDomain`
/// is intentionally treated as an opaque system-player failure because Apple does
/// not publish stable meanings for its numeric codes. A multi-item queue can still
/// contain an unresolved entry even when the selected song is playable. A single
/// item can also fail while the system player recovers, so retry it once after a
/// short delay. Network, authorization and subscription failures
/// stay on their original error path instead of being duplicated.
public enum AppleMusicQueueRecoveryPolicy {
    public static let musicPlayerErrorDomain = "MPMusicPlayerControllerErrorDomain"
    public static let retryDelay: Duration = .milliseconds(750)

    public enum StartFailure: Error {
        case preparing(any Error)
        case playing(any Error)
        case rejectedLibraryItem(any Error)

        public var underlyingError: any Error {
            switch self {
            case .preparing(let error), .playing(let error), .rejectedLibraryItem(let error): error
            }
        }

        public var failedWhilePlaying: Bool {
            if case .playing = self { return true }
            return false
        }

        public var stage: String { failedWhilePlaying ? "play" : "prepare" }

        fileprivate var failedToPrepareItem: Bool {
            guard case .preparing(let error) = self else { return false }
            let ns = error as NSError
            return ns.domain == musicPlayerErrorDomain && ns.code == 6
                && !AppleMusicPlaybackFailurePolicy.classify(error, catalogPlaybackWasVerified: true).stopsSource
        }
    }

    public enum StartResult: Equatable, Sendable { case original, singleItem, catalogItem }

    /// Only a unique, explicit catalog reference can substitute for a library row.
    public static func catalogID(for libraryID: String, explicitIDs: Set<String>) -> String? {
        guard explicitIDs.count == 1, let id = explicitIDs.first,
              id != libraryID, let number = UInt64(id), number > 0, String(number) == id else { return nil }
        return id
    }

    /// Isolate a failed queue before trying the selected library item's catalog
    /// counterpart. The same queue occurrence owns all attempts, including when
    /// another copy of the recording appears earlier in the playlist.
    @MainActor
    public static func startWithRecovery<Item: Sendable>(
        items: [Item], index: Int, entryIDs: [UUID]?, source: AppleMusicPlaybackSource,
        canContinue: @MainActor () -> Bool,
        start: @MainActor ([Item], Int, [UUID]?) async throws -> Void,
        beforeRetry: @MainActor (StartFailure) async throws -> Void,
        catalogItem: @MainActor (Item) async throws -> Item?
    ) async throws -> StartResult {
        func checkRequest() throws {
            try Task.checkCancellation()
            guard canContinue() else { throw CancellationError() }
        }
        func attempt(_ queue: [Item], _ selected: Int, _ ids: [UUID]?) async throws {
            try checkRequest()
            do {
                try await start(queue, selected, ids)
            } catch let failure as StartFailure {
                try checkRequest()
                let ns = failure.underlyingError as NSError
                guard shouldTreatAsStarted(errorDomain: ns.domain, errorCode: ns.code,
                                           failedWhilePlaying: failure.failedWhilePlaying) else { throw failure }
            }
            try checkRequest()
        }
        guard items.indices.contains(index), entryIDs == nil || entryIDs?.count == items.count else {
            throw CancellationError()
        }
        do {
            try await attempt(items, index, entryIDs)
            return .original
        } catch let failure as StartFailure {
            let error = failure.underlyingError
            guard shouldRetryWithStartingItemOnly(errorDomain: (error as NSError).domain, queueItemCount: items.count),
                  !AppleMusicPlaybackFailurePolicy.classify(error, catalogPlaybackWasVerified: true).stopsSource
            else { throw failure }
            try await beforeRetry(failure)
        }
        let selectedIDs = entryIDs.map { [$0[index]] }
        do {
            try await attempt([items[index]], 0, selectedIDs)
            return .singleItem
        } catch let failure as StartFailure {
            guard source == .catalogBackedUserLibrary, failure.failedToPrepareItem else { throw failure }
            let replacement = try await catalogItem(items[index])
            try checkRequest()
            guard let replacement else { throw StartFailure.rejectedLibraryItem(failure.underlyingError) }
            do {
                try await attempt([replacement], 0, selectedIDs)
                return .catalogItem
            } catch let final as StartFailure where final.failedToPrepareItem {
                throw StartFailure.rejectedLibraryItem(final.underlyingError)
            }
        }
    }

    public static func shouldRetryWithStartingItemOnly(
        errorDomain: String,
        queueItemCount: Int
    ) -> Bool {
        errorDomain == musicPlayerErrorDomain && queueItemCount > 0
    }

    /// Error 2 is a known MusicKit quirk only when `play()` itself reports it.
    /// A failure from `prepareToPlay()` means the queue never became ready and
    /// must not be projected as successful playback.
    public static func shouldTreatAsStarted(
        errorDomain: String,
        errorCode: Int,
        failedWhilePlaying: Bool
    ) -> Bool {
        errorDomain == musicPlayerErrorDomain
            && errorCode == 2
            && failedWhilePlaying
    }

    /// Resume keeps the existing queue and position. Recheck ownership after
    /// each suspension so a pause or native transition cannot resume an old entry.
    @MainActor
    public static func resumePlayback(
        hasCurrentEntry: Bool,
        canContinue: () -> Bool,
        isPlaying: () -> Bool,
        play: () async throws -> Void,
        prepare: () async throws -> Void,
        restorePosition: () -> Void,
        onRetry: (any Error) -> Void,
        waitBeforeRetry: () async throws -> Void = { try await Task.sleep(for: retryDelay) }
    ) async throws {
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard canContinue() else { throw CancellationError() }
        }
        try checkCurrent()
        do {
            try await play()
        } catch {
            try checkCurrent()
            if isPlaying() { return }
            guard hasCurrentEntry,
                  shouldRetryWithStartingItemOnly(
                    errorDomain: (error as NSError).domain,
                    queueItemCount: 1
                  ) else { throw error }
            onRetry(error)
            try await waitBeforeRetry()
            try checkCurrent()
            if isPlaying() { return }
            try await prepare()
            try checkCurrent()
            if isPlaying() { return }
            restorePosition()
            try await play()
        }
        try checkCurrent()
    }
}
