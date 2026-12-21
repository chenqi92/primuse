import Foundation
import Testing
@testable import PrimuseKit

@Suite("Apple Music queue mirror policy")
struct AppleMusicQueueMirrorPolicyTests {
    @Test("Resolved native entries preserve each occurrence of a repeated song")
    func bindsResolvedEntryIDsByVerifiedOrder() {
        let ids = (0..<4).map { _ in UUID() }
        let nativeIDs = ["resolved-a1", "resolved-b", "resolved-a2", "resolved-c"]
        let mapping = AppleMusicQueueMirrorPolicy.resolvedEntryIDs(
            nativeEntryIDs: nativeIDs,
            nativeSongIDs: ["a", "b", "a", "c"],
            expectedSongIDs: ["a", "b", "a", "c"], queueEntryIDs: ids
        )
        #expect(mapping?["resolved-a1"] == ids[0])
        #expect(mapping?["resolved-a2"] == ids[2])
        #expect(mapping?.count == 4)
    }

    @Test("Partial, reordered, or unresolved snapshots never guess repeated occurrences")
    func resolvesOnlyUniqueSongsWithoutVerifiedOrder() {
        let ids = [UUID(), UUID(), UUID()]
        let snapshots: [[String?]] = [["a", "b"], ["b", "a", "a"], ["a", nil, "a"]]
        for snapshot in snapshots {
            let mapping = AppleMusicQueueMirrorPolicy.resolvedEntryIDs(
                nativeEntryIDs: snapshot.indices.map { "entry-\($0)" },
                nativeSongIDs: snapshot, expectedSongIDs: ["a", "b", "a"], queueEntryIDs: ids
            )
            if let uniqueIndex = snapshot.firstIndex(of: "b") {
                #expect(mapping == ["entry-\(uniqueIndex)": ids[1]])
            } else {
                #expect(mapping == nil)
            }
        }
    }

    @Test("Local entries with no Song item follow native automatic transitions")
    func mapsMetadataOnlyLocalEntries() {
        let identities = AppleMusicTrackIdentityIndex([
            .init(itemID: "local-a", title: "First", artist: "Artist"),
            .init(itemID: "local-b", title: "Second", artist: "Artist")
        ])
        let songIDs = ["First", "Second"].map {
            AppleMusicQueueMirrorPolicy.songID(
                resolvedIdentity: nil, entryTitle: $0, entrySubtitle: "Artist", identities: identities
            )
        }
        let ids = [UUID(), UUID()]
        let mapping = AppleMusicQueueMirrorPolicy.resolvedEntryIDs(
            nativeEntryIDs: ["native-first", "native-second"], nativeSongIDs: songIDs,
            expectedSongIDs: ["local-a", "local-b"], queueEntryIDs: ids
        )
        #expect(mapping?["native-first"] == ids[0])
        #expect(mapping?["native-second"] == ids[1])
    }

    @Test("An unresolved neighbor cannot freeze the current song's queue position")
    func resolvesCurrentSongIndependentlyOfNeighbors() {
        let ids = [UUID(), UUID(), UUID()]
        let mapping = AppleMusicQueueMirrorPolicy.resolvedEntryIDs(
            nativeEntryIDs: ["n-a", "n-b", "n-c"], nativeSongIDs: [nil, "b", nil],
            expectedSongIDs: ["a", "b", "c"], queueEntryIDs: ids
        )
        #expect(mapping == ["n-b": ids[1]])
    }

    @Test("Metadata-only duplicate songs retain separate occurrences in verified order")
    func mapsMetadataOnlyRepeatedOccurrences() {
        let identities = AppleMusicTrackIdentityIndex([
            .init(itemID: "a", title: "First", artist: "Artist"),
            .init(itemID: "b", title: "Second", artist: "Artist")
        ])
        let songIDs = ["First", "Second", "First"].map {
            AppleMusicQueueMirrorPolicy.songID(
                resolvedIdentity: nil, entryTitle: $0, entrySubtitle: "Artist", identities: identities
            )
        }
        let ids = [UUID(), UUID(), UUID()]
        let mapping = AppleMusicQueueMirrorPolicy.resolvedEntryIDs(
            nativeEntryIDs: ["n-a1", "n-b", "n-a2"], nativeSongIDs: songIDs,
            expectedSongIDs: ["a", "b", "a"], queueEntryIDs: ids
        )
        #expect(mapping?["n-a1"] == ids[0])
        #expect(mapping?["n-a2"] == ids[2])
    }

    @Test("Missing or ambiguous display metadata must not select another recording")
    func rejectsAmbiguousMetadata() {
        let identities = AppleMusicTrackIdentityIndex([
            .init(itemID: "studio", title: "Same", artist: "Artist", album: "Studio"),
            .init(itemID: "live", title: "Same", artist: "Artist", album: "Live")
        ])
        for subtitle: String? in [nil, "Artist", "Someone else"] {
            #expect(AppleMusicQueueMirrorPolicy.songID(
                resolvedIdentity: nil, entryTitle: "Same", entrySubtitle: subtitle, identities: identities
            ) == nil)
        }
        #expect(AppleMusicQueueMirrorPolicy.songID(
            resolvedIdentity: .init(itemID: "live", title: "Same"),
            entryTitle: "Same", entrySubtitle: "Artist", identities: identities
        ) == "live")
    }

    @Test("Filtered native snapshots still map uniquely identified songs")
    func mapsFilteredQueue() {
        let ids = [UUID(), UUID(), UUID()]
        #expect(AppleMusicQueueMirrorPolicy.resolvedEntryIDs(
            nativeEntryIDs: ["n-c"], nativeSongIDs: ["c"],
            expectedSongIDs: ["a", "b", "c"], queueEntryIDs: ids
        ) == ["n-c": ids[2]])
        #expect(AppleMusicQueueMirrorPolicy.resolvedEntryIDs(
            nativeEntryIDs: ["n-c1", "n-c2"], nativeSongIDs: ["c", "c"],
            expectedSongIDs: ["a", "b", "c"], queueEntryIDs: ids
        ) == nil)
    }

    @Test("Duplicate native or Primuse entry IDs cannot collapse occurrences")
    func rejectsNonUniqueEntryIDs() {
        let first = UUID(), second = UUID()
        #expect(AppleMusicQueueMirrorPolicy.resolvedEntryIDs(
            nativeEntryIDs: ["a", "a"], nativeSongIDs: ["song", "song"],
            expectedSongIDs: ["song", "song"], queueEntryIDs: [first, second]
        ) == nil)
        #expect(AppleMusicQueueMirrorPolicy.resolvedEntryIDs(
            nativeEntryIDs: ["a", "b"], nativeSongIDs: ["song", "song"],
            expectedSongIDs: ["song", "song"], queueEntryIDs: [first, first]
        ) == nil)
    }

    @Test("Cancelled or superseded mirrors cannot replace a newer queue")
    func rejectsStaleMirrorSessions() {
        #expect(!AppleMusicQueueMirrorPolicy.isActiveSession(
            sessionGeneration: 4,
            activeGeneration: 5,
            isCancelled: false
        ))
        #expect(!AppleMusicQueueMirrorPolicy.isActiveSession(
            sessionGeneration: 5,
            activeGeneration: 5,
            isCancelled: true
        ))
        #expect(!AppleMusicQueueMirrorPolicy.shouldApplySnapshot(
            sessionGeneration: 4,
            activeGeneration: 5,
            isCancelled: false,
            primuseOwnsCanonicalQueue: false,
            snapshotCount: 12
        ))
        #expect(!AppleMusicQueueMirrorPolicy.shouldApplySnapshot(
            sessionGeneration: 5,
            activeGeneration: 5,
            isCancelled: true,
            primuseOwnsCanonicalQueue: false,
            snapshotCount: 12
        ))
    }

    @Test("Mixed queues and transient empty snapshots remain Primuse-owned")
    func protectsCanonicalQueue() {
        #expect(!AppleMusicQueueMirrorPolicy.shouldApplySnapshot(
            sessionGeneration: 5,
            activeGeneration: 5,
            isCancelled: false,
            primuseOwnsCanonicalQueue: true,
            snapshotCount: 12
        ))
        #expect(!AppleMusicQueueMirrorPolicy.shouldApplySnapshot(
            sessionGeneration: 5,
            activeGeneration: 5,
            isCancelled: false,
            primuseOwnsCanonicalQueue: false,
            snapshotCount: 0
        ))
    }

    @Test("Only a current non-empty Apple-Music-only snapshot can apply")
    func acceptsCurrentMusicKitSnapshot() {
        #expect(AppleMusicQueueMirrorPolicy.shouldApplySnapshot(
            sessionGeneration: 5,
            activeGeneration: 5,
            isCancelled: false,
            primuseOwnsCanonicalQueue: false,
            snapshotCount: 12
        ))
    }
}

@Suite("Apple Music queue ownership policy")
struct AppleMusicQueueOwnershipPolicyTests {
    @Test("Every explicit Primuse queue remains canonical")
    func keepsPureAndMixedQueuesPrimuseManaged() {
        #expect(AppleMusicQueueOwnershipPolicy.shouldUsePrimuseQueue(
            selectedQueueEntryMatches: true
        ))
        #expect(!AppleMusicQueueOwnershipPolicy.shouldUsePrimuseQueue(
            selectedQueueEntryMatches: false
        ))
    }
}

@Suite("Apple Music audio-session interruption policy")
struct AppleMusicAudioSessionInterruptionPolicyTests {
    @Test("Started MusicKit playback owns interruption recovery")
    func delegatesStartedPlaybackToMusicKit() {
        #expect(AppleMusicAudioSessionInterruptionPolicy.shouldDeferToSystemTransport(
            hasActivePlaybackRequest: true,
            requestIsPending: false
        ))
    }

    @Test("MusicKit's own start interrupting a pending request keeps that start")
    func delegatesInFlightStartToMusicKit() {
        #expect(AppleMusicAudioSessionInterruptionPolicy.shouldDeferToSystemTransport(
            hasActivePlaybackRequest: true,
            requestIsPending: true,
            systemStartIsInFlight: true
        ))
    }

    @Test("Pending requests before MusicKit and local playback keep existing handling")
    func keepsPendingAndLocalHandling() {
        #expect(!AppleMusicAudioSessionInterruptionPolicy.shouldDeferToSystemTransport(
            hasActivePlaybackRequest: true,
            requestIsPending: true
        ))
        #expect(!AppleMusicAudioSessionInterruptionPolicy.shouldDeferToSystemTransport(
            hasActivePlaybackRequest: true,
            requestIsPending: true,
            systemStartIsInFlight: false
        ))
        #expect(!AppleMusicAudioSessionInterruptionPolicy.shouldDeferToSystemTransport(
            hasActivePlaybackRequest: false,
            requestIsPending: false
        ))
        #expect(!AppleMusicAudioSessionInterruptionPolicy.shouldDeferToSystemTransport(
            hasActivePlaybackRequest: false,
            requestIsPending: false,
            systemStartIsInFlight: true
        ))
    }

    @Test("Only resumed clock progress clears end suppression")
    func clearsSuppressionAfterProgress() {
        #expect(AppleMusicAudioSessionInterruptionPolicy.shouldClearSuppression(
            isPlaying: true,
            madeProgress: true
        ))
        #expect(!AppleMusicAudioSessionInterruptionPolicy.shouldClearSuppression(
            isPlaying: true,
            madeProgress: false
        ))
        #expect(!AppleMusicAudioSessionInterruptionPolicy.shouldClearSuppression(
            isPlaying: false,
            madeProgress: true
        ))
    }
}

@Suite("Apple Music start failure skip policy")
struct AppleMusicStartFailureSkipPolicyTests {
    @Test("A song that cannot start skips like a broken local file, up to a bound")
    func boundsSkipsInARow() {
        var policy = AppleMusicStartFailureSkipPolicy()
        for attempt in 0..<AppleMusicStartFailureSkipPolicy.maximumSkips {
            let skipped = policy.shouldSkip(failureStopsSource: false, at: TimeInterval(attempt * 15))
            #expect(skipped)
        }
        let skippedPastBound = policy.shouldSkip(failureStopsSource: false, at: 80)
        #expect(!skippedPastBound)
    }

    @Test("Authorization and subscription failures stay on the song without using the budget")
    func sourceWideFailuresStayOnTheSong() {
        var policy = AppleMusicStartFailureSkipPolicy()
        let skippedSourceWide = policy.shouldSkip(failureStopsSource: true, at: 0)
        #expect(!skippedSourceWide)
        for attempt in 0..<AppleMusicStartFailureSkipPolicy.maximumSkips {
            let skipped = policy.shouldSkip(failureStopsSource: false, at: TimeInterval(attempt))
            #expect(skipped)
        }
    }

    @Test("Failures spread far apart do not add up")
    func oldSkipsExpire() {
        var policy = AppleMusicStartFailureSkipPolicy()
        for attempt in 0..<AppleMusicStartFailureSkipPolicy.maximumSkips {
            _ = policy.shouldSkip(failureStopsSource: false, at: TimeInterval(attempt))
        }
        let skippedWithinWindow = policy.shouldSkip(failureStopsSource: false, at: 10)
        #expect(!skippedWithinWindow)
        let skippedAfterWindow = policy.shouldSkip(
            failureStopsSource: false,
            at: 4 + AppleMusicStartFailureSkipPolicy.window
        )
        #expect(skippedAfterWindow)
    }

    @Test("A successful start ends the run of failures")
    func startEndsTheRun() {
        var policy = AppleMusicStartFailureSkipPolicy()
        for attempt in 0..<AppleMusicStartFailureSkipPolicy.maximumSkips {
            _ = policy.shouldSkip(failureStopsSource: false, at: TimeInterval(attempt))
        }
        policy.recordStart()
        let skippedAfterStart = policy.shouldSkip(failureStopsSource: false, at: 6)
        #expect(skippedAfterStart)
    }
}

@Suite("Apple Music subscription gate policy")
struct AppleMusicSubscriptionGatePolicyTests {
    @Test("Catalog results require subscription capability")
    func gatesCatalogPlayback() {
        #expect(AppleMusicSubscriptionGatePolicy.requiresCatalogCapability(for: .catalog))
    }

    @Test("Catalog-backed library songs retain the crash-prevention gate")
    func gatesCatalogBackedLibraryPlayback() {
        #expect(AppleMusicSubscriptionGatePolicy.requiresCatalogCapability(
            for: .catalogBackedUserLibrary
        ))
    }

    @Test("Only confirmed library-only songs bypass the catalog gate")
    func allowsImportedLibraryPlaybackWithoutSubscription() {
        #expect(!AppleMusicSubscriptionGatePolicy.requiresCatalogCapability(
            for: .subscriptionIndependentUserLibrary
        ))
    }
}

@Suite("Apple Music system queue policy")
struct AppleMusicSystemQueuePolicyTests {
    @Test("Imported library tracks keep continuous imported playback")
    func keepsImportedQueue() {
        let plan = AppleMusicSystemQueuePolicy.plan(
            startingItemID: "i.two",
            startingSource: .subscriptionIndependentUserLibrary,
            queuedItemIDs: ["i.one", "i.two", "i.three"],
            queuedSources: Array(
                repeating: .subscriptionIndependentUserLibrary,
                count: 3
            )
        )

        #expect(plan == AppleMusicSystemQueuePlan(
            retainedIndices: [0, 1, 2],
            startIndex: 1
        ))
    }

    @Test("Imported starts exclude catalog-backed queue entries")
    func filtersCatalogEntriesAfterImportedStart() {
        let plan = AppleMusicSystemQueuePolicy.plan(
            startingItemID: "i.imported-two",
            startingSource: .subscriptionIndependentUserLibrary,
            queuedItemIDs: ["i.imported-one", "i.imported-two", "i.catalog", "12345"],
            queuedSources: [
                .subscriptionIndependentUserLibrary,
                .subscriptionIndependentUserLibrary,
                .catalogBackedUserLibrary,
                .catalog,
            ]
        )

        #expect(plan == AppleMusicSystemQueuePlan(
            retainedIndices: [0, 1],
            startIndex: 1
        ))
    }

    @Test("Signed decimal local rows keep order while catalog rows are filtered")
    func filtersCatalogEntriesFromDecimalLocalQueue() {
        let plan = AppleMusicSystemQueuePolicy.plan(
            startingItemID: "-350135260054884126",
            startingSource: .subscriptionIndependentUserLibrary,
            queuedItemIDs: [
                "6867642289211602051",
                "catalog-123",
                "-350135260054884126",
                "i.catalog-backed",
            ],
            queuedSources: [
                .subscriptionIndependentUserLibrary,
                .catalog,
                .subscriptionIndependentUserLibrary,
                .catalogBackedUserLibrary,
            ]
        )

        #expect(plan == AppleMusicSystemQueuePlan(
            retainedIndices: [0, 2],
            startIndex: 1
        ))
    }

    @Test("Catalog and unverified starts retain the guarded queue")
    func guardedStartsRetainQueue() {
        for source in [
            AppleMusicPlaybackSource.catalog,
            .catalogBackedUserLibrary,
            .unverifiedUserLibrary,
        ] {
            let plan = AppleMusicSystemQueuePolicy.plan(
                startingItemID: "guarded",
                startingSource: source,
                queuedItemIDs: ["imported", "guarded", "catalog"],
                queuedSources: [
                    .subscriptionIndependentUserLibrary,
                    source,
                    .catalog,
                ]
            )

            #expect(plan == AppleMusicSystemQueuePlan(
                retainedIndices: [0, 1, 2],
                startIndex: 1
            ))
            #expect(AppleMusicSubscriptionGatePolicy.requiresCatalogCapability(for: source))
        }
    }

    @Test("A stale queue without the requested item falls back to that item only")
    func rejectsQueueMissingStartingItem() {
        let plan = AppleMusicSystemQueuePolicy.plan(
            startingItemID: "i.requested",
            startingSource: .subscriptionIndependentUserLibrary,
            queuedItemIDs: ["i.stale", "catalog"],
            queuedSources: [.subscriptionIndependentUserLibrary, .catalog]
        )

        #expect(plan == nil)
    }
}

@Suite("Apple Music queue recovery policy")
struct AppleMusicQueueRecoveryPolicyTests {
    @Test("System-player failures retry selected songs even in single-item queues")
    func retriesNonemptySystemQueues() {
        #expect(AppleMusicQueueRecoveryPolicy.shouldRetryWithStartingItemOnly(
            errorDomain: AppleMusicQueueRecoveryPolicy.musicPlayerErrorDomain,
            queueItemCount: 61
        ))
        #expect(AppleMusicQueueRecoveryPolicy.shouldRetryWithStartingItemOnly(
            errorDomain: AppleMusicQueueRecoveryPolicy.musicPlayerErrorDomain,
            queueItemCount: 1
        ))
        #expect(!AppleMusicQueueRecoveryPolicy.shouldRetryWithStartingItemOnly(
            errorDomain: AppleMusicQueueRecoveryPolicy.musicPlayerErrorDomain,
            queueItemCount: 0
        ))
        #expect(!AppleMusicQueueRecoveryPolicy.shouldRetryWithStartingItemOnly(
            errorDomain: "NSURLErrorDomain",
            queueItemCount: 61
        ))
    }

    @Test("Error 2 is accepted only after the play command")
    func acceptsSpuriousErrorOnlyWhilePlaying() {
        #expect(AppleMusicQueueRecoveryPolicy.shouldTreatAsStarted(
            errorDomain: AppleMusicQueueRecoveryPolicy.musicPlayerErrorDomain,
            errorCode: 2,
            failedWhilePlaying: true
        ))
        #expect(!AppleMusicQueueRecoveryPolicy.shouldTreatAsStarted(
            errorDomain: AppleMusicQueueRecoveryPolicy.musicPlayerErrorDomain,
            errorCode: 2,
            failedWhilePlaying: false
        ))
        for code in [1, 6] {
            for failedWhilePlaying in [false, true] {
                #expect(!AppleMusicQueueRecoveryPolicy.shouldTreatAsStarted(
                    errorDomain: AppleMusicQueueRecoveryPolicy.musicPlayerErrorDomain,
                    errorCode: code,
                    failedWhilePlaying: failedWhilePlaying
                ))
            }
        }
    }
}

@Suite("Apple Music resume recovery")
@MainActor
struct AppleMusicResumeRecoveryTests {
    private let playerError = NSError(
        domain: AppleMusicQueueRecoveryPolicy.musicPlayerErrorDomain,
        code: 1
    )

    @Test("A transient failure prepares once and restores position before playing")
    func resumesAfterTransientFailure() async throws {
        var commands: [String] = []
        var playCount = 0
        try await AppleMusicQueueRecoveryPolicy.resumePlayback(
            hasCurrentEntry: true,
            canContinue: { true },
            isPlaying: { false },
            play: {
                commands.append("play")
                playCount += 1
                if playCount == 1 { throw playerError }
            },
            prepare: { commands.append("prepare") },
            restorePosition: { commands.append("restore") },
            onRetry: { _ in commands.append("retry") },
            waitBeforeRetry: { commands.append("wait") }
        )
        #expect(commands == ["play", "retry", "wait", "prepare", "restore", "play"])
    }

    @Test("Persistent failures stop after one retry")
    func limitsRetries() async {
        var playCount = 0
        do {
            try await AppleMusicQueueRecoveryPolicy.resumePlayback(
                hasCurrentEntry: true,
                canContinue: { true },
                isPlaying: { false },
                play: { playCount += 1; throw playerError },
                prepare: {},
                restorePosition: {},
                onRetry: { _ in },
                waitBeforeRetry: {}
            )
            Issue.record("Expected the retry failure")
        } catch {
            #expect((error as NSError).domain == playerError.domain)
        }
        #expect(playCount == 2)
    }

    @Test("An invalidated entry never restores position or plays again", arguments: [false, true])
    func cancelsAfterSuspension(duringPrepare: Bool) async {
        var current = true
        var playCount = 0
        var prepareCount = 0
        var restored = false
        do {
            try await AppleMusicQueueRecoveryPolicy.resumePlayback(
                hasCurrentEntry: true,
                canContinue: { current },
                isPlaying: { false },
                play: { playCount += 1; throw playerError },
                prepare: { prepareCount += 1; current = false },
                restorePosition: { restored = true },
                onRetry: { _ in },
                waitBeforeRetry: { if !duringPrepare { current = false } }
            )
            Issue.record("Expected cancellation after the request or entry changed")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(playCount == 1)
        #expect(prepareCount == (duringPrepare ? 1 : 0))
        #expect(!restored)
    }

    @Test("Playback that recovers during the wait is left untouched")
    func preservesRecoveredPlayback() async throws {
        var playing = false
        var commands: [String] = []
        try await AppleMusicQueueRecoveryPolicy.resumePlayback(
            hasCurrentEntry: true,
            canContinue: { true },
            isPlaying: { playing },
            play: { commands.append("play"); throw playerError },
            prepare: { commands.append("prepare") },
            restorePosition: { commands.append("restore") },
            onRetry: { _ in },
            waitBeforeRetry: { playing = true }
        )
        #expect(commands == ["play"])
    }

    @Test("Missing entries and non-player errors do not retry", arguments: [false, true])
    func doesNotRetryUnrecoverableRequest(hasCurrentEntry: Bool) async {
        let failure = hasCurrentEntry ? NSError(domain: NSURLErrorDomain, code: -1009) : playerError
        var commands: [String] = []
        do {
            try await AppleMusicQueueRecoveryPolicy.resumePlayback(
                hasCurrentEntry: hasCurrentEntry,
                canContinue: { true },
                isPlaying: { false },
                play: { commands.append("play"); throw failure },
                prepare: { commands.append("prepare") },
                restorePosition: { commands.append("restore") },
                onRetry: { _ in commands.append("retry") },
                waitBeforeRetry: { commands.append("wait") }
            )
            Issue.record("Expected the original error")
        } catch {
            #expect((error as NSError).domain == failure.domain)
            #expect((error as NSError).code == failure.code)
        }
        #expect(commands == ["play"])
    }
}

@Suite("Apple Music playback source resolver")
struct AppleMusicPlaybackSourceResolverTests {
    @Test("A non-library identifier is a catalog result")
    func resolvesCatalogResult() {
        #expect(AppleMusicPlaybackSourceResolver.resolve(
            itemID: "123456789",
            explicitCatalogIDs: [],
            genericPlayParameterIDs: [],
            confirmedLibraryIDs: []
        ) == .catalog)
    }

    @Test("A library row with a catalog identifier remains subscription-backed")
    func resolvesCatalogBackedLibraryItem() {
        #expect(AppleMusicPlaybackSourceResolver.resolve(
            itemID: "i.library-song",
            explicitCatalogIDs: ["123456789"],
            genericPlayParameterIDs: ["i.library-song"],
            confirmedLibraryIDs: ["i.library-song"]
        ) == .catalogBackedUserLibrary)

        #expect(AppleMusicPlaybackSourceResolver.resolve(
            itemID: "i.library-song",
            explicitCatalogIDs: [],
            genericPlayParameterIDs: ["i.library-song", "123456789"],
            confirmedLibraryIDs: ["i.library-song"]
        ) == .catalogBackedUserLibrary)
    }

    @Test("An unverified library row fails closed")
    func resolvesUnknownLibraryItem() {
        #expect(AppleMusicPlaybackSourceResolver.resolve(
            itemID: "i.unknown-song",
            explicitCatalogIDs: [],
            genericPlayParameterIDs: [],
            confirmedLibraryIDs: []
        ) == .unverifiedUserLibrary)

        #expect(AppleMusicPlaybackSourceResolver.resolve(
            itemID: "i.unknown-song",
            explicitCatalogIDs: [],
            genericPlayParameterIDs: ["i.unknown-song"],
            confirmedLibraryIDs: []
        ) == .unverifiedUserLibrary)

        #expect(AppleMusicPlaybackSourceResolver.resolve(
            itemID: "i.unknown-song",
            explicitCatalogIDs: [],
            genericPlayParameterIDs: ["i.unknown-song"],
            confirmedLibraryIDs: ["i.different-song"]
        ) == .unverifiedUserLibrary)

        #expect(AppleMusicSubscriptionGatePolicy.requiresCatalogCapability(
            for: .unverifiedUserLibrary
        ))
    }

    @Test("A decoded library identifier without local provenance fails closed")
    func rejectsUnprovenLibraryItem() {
        #expect(AppleMusicPlaybackSourceResolver.resolve(
            itemID: "i.imported-song",
            explicitCatalogIDs: [],
            genericPlayParameterIDs: ["i.imported-song"],
            confirmedLibraryIDs: ["i.imported-song"]
        ) == .unverifiedUserLibrary)
    }

    @Test("Signed decimal Music.app IDs require trusted local-file provenance")
    func resolvesDecimalLocalFileItems() {
        for itemID in ["6867642289211602051", "-350135260054884126"] {
            #expect(AppleMusicPlaybackSourceResolver.resolve(
                itemID: itemID,
                explicitCatalogIDs: [],
                genericPlayParameterIDs: [itemID],
                confirmedLibraryIDs: [],
                confirmedLocalFileIDs: [itemID]
            ) == .subscriptionIndependentUserLibrary)

            #expect(AppleMusicPlaybackSourceResolver.resolve(
                itemID: itemID,
                explicitCatalogIDs: [],
                genericPlayParameterIDs: [itemID],
                confirmedLibraryIDs: [],
                confirmedLocalFileIDs: []
            ) == .catalog)
        }
    }

    @Test("A trusted persistent ID is not mistaken for a catalog ID")
    func resolvesLibraryIDWithLocalPersistentAlias() {
        #expect(AppleMusicPlaybackSourceResolver.resolve(
            itemID: "i.imported-song",
            explicitCatalogIDs: [],
            genericPlayParameterIDs: ["i.imported-song", "6867642289211602051"],
            confirmedLibraryIDs: ["i.imported-song"],
            confirmedLocalFileIDs: ["6867642289211602051"]
        ) == .subscriptionIndependentUserLibrary)
    }

    @Test("Catalog identity takes priority over local-file provenance")
    func keepsCatalogGateForCatalogBackedLocalRows() {
        #expect(AppleMusicPlaybackSourceResolver.resolve(
            itemID: "6867642289211602051",
            explicitCatalogIDs: ["catalog-123"],
            genericPlayParameterIDs: ["6867642289211602051"],
            confirmedLibraryIDs: [],
            confirmedLocalFileIDs: ["6867642289211602051"]
        ) == .catalogBackedUserLibrary)
    }

    @Test("Persistent ID aliases cover signed MusicKit representations")
    func createsSignedPersistentIDAliases() {
        #expect(AppleMusicLocalFileIdentity.playbackIdentifiers(
            forPersistentID: 6_867_642_289_211_602_051
        ).contains("6867642289211602051"))
        #expect(AppleMusicLocalFileIdentity.playbackIdentifiers(
            forPersistentID: 0xFB24_11D6_0916_F0E2
        ).contains("-350135260054884126"))
        #expect(AppleMusicLocalFileIdentity.playbackIdentifiers(
            forPersistentID: 0xFB24_11D6_0916_F0E2
        ).contains("fb2411d60916f0e2"))
        #expect(AppleMusicLocalFileIdentity.playbackIdentifiers(
            forPersistentID: 0x123
        ).contains("0000000000000123"))
    }

    @Test("Cold lookup uses the library only for confirmed library identities")
    func choosesColdLookupEndpoint() {
        #expect(AppleMusicItemLookupPolicy.shouldUseUserLibrary(
            itemID: "i.imported-song",
            confirmedLocalFileIDs: []
        ))
        #expect(AppleMusicItemLookupPolicy.shouldUseUserLibrary(
            itemID: "-350135260054884126",
            confirmedLocalFileIDs: ["-350135260054884126"]
        ))
        #expect(!AppleMusicItemLookupPolicy.shouldUseUserLibrary(
            itemID: "123456789",
            confirmedLocalFileIDs: []
        ))
    }

    @Test("Local-file provenance requires a stable matching identifier")
    func validatesLocalFileProvenance() {
        let itemID = "6867642289211602051"
        #expect(AppleMusicLocalFileProvenancePolicy.confirmsLibrarySong(
            itemID: itemID,
            playParameterIDs: [itemID],
            persistentIDs: [itemID],
            confirmedLibraryIDs: [],
            confirmedLocalFileIDs: [itemID]
        ))

        #expect(!AppleMusicLocalFileProvenancePolicy.confirmsLibrarySong(
            itemID: itemID,
            playParameterIDs: [itemID],
            persistentIDs: ["different"],
            confirmedLibraryIDs: [],
            confirmedLocalFileIDs: [itemID]
        ))
        #expect(!AppleMusicLocalFileProvenancePolicy.confirmsLibrarySong(
            itemID: itemID,
            playParameterIDs: [itemID],
            persistentIDs: [],
            confirmedLibraryIDs: [],
            confirmedLocalFileIDs: ["different"]
        ))

        #expect(AppleMusicLocalFileProvenancePolicy.confirmsLibrarySong(
            itemID: "i.imported-song",
            playParameterIDs: ["i.imported-song"],
            persistentIDs: [itemID],
            confirmedLibraryIDs: ["i.imported-song"],
            confirmedLocalFileIDs: [itemID]
        ))

        #expect(AppleMusicLocalFileProvenancePolicy.confirmsLibrarySong(
            itemID: itemID,
            playParameterIDs: [],
            persistentIDs: [],
            confirmedLibraryIDs: [],
            confirmedLocalFileIDs: [itemID]
        ))
    }

    @Test("Only local non-DRM device music is subscription independent")
    func validatesLocalMediaEligibility() {
        #expect(AppleMusicLocalMediaEligibility.isSubscriptionIndependent(
            mediaTypeContainsMusic: true,
            hasAssetURL: true,
            isCloudItem: false,
            hasProtectedAsset: false
        ))
        #expect(!AppleMusicLocalMediaEligibility.isSubscriptionIndependent(
            mediaTypeContainsMusic: true,
            hasAssetURL: true,
            isCloudItem: true,
            hasProtectedAsset: false
        ))
        #expect(!AppleMusicLocalMediaEligibility.isSubscriptionIndependent(
            mediaTypeContainsMusic: true,
            hasAssetURL: true,
            isCloudItem: false,
            hasProtectedAsset: true
        ))
        #expect(!AppleMusicLocalMediaEligibility.isSubscriptionIndependent(
            mediaTypeContainsMusic: true,
            hasAssetURL: false,
            isCloudItem: false,
            hasProtectedAsset: false
        ))
        #expect(!AppleMusicLocalMediaEligibility.isSubscriptionIndependent(
            mediaTypeContainsMusic: false,
            hasAssetURL: true,
            isCloudItem: false,
            hasProtectedAsset: false
        ))
    }
}

@Suite("Apple Music playback-end policy")
struct AppleMusicPlaybackEndPolicyTests {
    @Test("A new paused occurrence drops the previous clock, native teardown keeps it")
    func differentiatesEntryChangeFromTeardown() {
        let first = UUID()
        #expect(AppleMusicPlaybackEndPolicy.changedTrack(
            previousEntry: first, currentEntry: UUID(), previousSong: "same", currentSong: "same"))
        #expect(AppleMusicPlaybackEndPolicy.changedTrack(
            previousEntry: first, currentEntry: nil, previousSong: "a", currentSong: "b"))
        #expect(!AppleMusicPlaybackEndPolicy.changedTrack(
            previousEntry: first, currentEntry: nil, previousSong: "a", currentSong: nil))
        #expect(!AppleMusicPlaybackEndPolicy.changedTrack(
            previousEntry: first, currentEntry: first, previousSong: "library", currentSong: "catalog"))
    }

    @Test("A paused track still ends when MusicKit resets its clock, including short tracks",
          arguments: [3.0, 240.0])
    func recognizesPausedEndAfterTimeReset(duration: Double) {
        let reset = AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
            playbackTime: 0, furthestObservedTime: duration - 0.25, hasCurrentEntry: true, duration: duration)
        #expect(AppleMusicPlaybackEndPolicy.shouldAdvance(
            hasObservedActivePlayback: true, isStopped: false, isPaused: true, wasPausedByUser: false,
            isPlaybackInterrupted: false, isNearEnd: true, clockResetAfterPlayback: reset,
            stalledNearEndSampleCount: 0, stallSampleThreshold: 6
        ))
        #expect(AppleMusicPlaybackEndPolicy.shouldAdvance(
            hasObservedActivePlayback: true, isStopped: false, isPaused: true, wasPausedByUser: false,
            isPlaybackInterrupted: false, isNearEnd: true, reachedDuration: true,
            stalledNearEndSampleCount: 0, stallSampleThreshold: 6))
    }

    @Test("A frozen playing clock eventually advances")
    func recognizesFrozenPlayingEnd() {
        let nearEnd = AppleMusicPlaybackEndPolicy.isNearEnd(
            duration: 180,
            playbackTime: 178,
            furthestObservedTime: 178
        )

        #expect(nearEnd)
        #expect(!AppleMusicPlaybackEndPolicy.shouldAdvance(
            hasObservedActivePlayback: true,
            isStopped: false,
            isPaused: false,
            wasPausedByUser: false,
            isPlaybackInterrupted: false,
            isNearEnd: nearEnd,
            stalledNearEndSampleCount: 5,
            stallSampleThreshold: 6
        ))
        #expect(AppleMusicPlaybackEndPolicy.shouldAdvance(
            hasObservedActivePlayback: true,
            isStopped: false,
            isPaused: false,
            wasPausedByUser: false,
            isPlaybackInterrupted: false,
            isNearEnd: nearEnd,
            stalledNearEndSampleCount: 6,
            stallSampleThreshold: 6
        ))
    }

    @Test("An app or lock-screen pause with a held clock never advances", arguments: [true, false])
    func rejectsManualPauseAndEarlyStall(pausedByApp: Bool) {
        #expect(!AppleMusicPlaybackEndPolicy.shouldAdvance(
            hasObservedActivePlayback: true, isStopped: false, isPaused: true, wasPausedByUser: pausedByApp,
            isPlaybackInterrupted: false, isNearEnd: true, stalledNearEndSampleCount: 6, stallSampleThreshold: 6
        ))
        #expect(!AppleMusicPlaybackEndPolicy.isNearEnd(duration: 180, playbackTime: 120, furthestObservedTime: 120))
    }

    @Test("An audio-session interruption never advances near the end")
    func rejectsInterruptedPauseOrFrozenClock() {
        #expect(!AppleMusicPlaybackEndPolicy.shouldAdvance(
            hasObservedActivePlayback: true,
            isStopped: false,
            isPaused: true,
            wasPausedByUser: false,
            isPlaybackInterrupted: true,
            isNearEnd: true,
            stalledNearEndSampleCount: 12,
            stallSampleThreshold: 6
        ))
        #expect(!AppleMusicPlaybackEndPolicy.shouldAdvance(
            hasObservedActivePlayback: true,
            isStopped: true,
            isPaused: false,
            wasPausedByUser: false,
            isPlaybackInterrupted: true,
            isNearEnd: true,
            stalledNearEndSampleCount: 12,
            stallSampleThreshold: 6
        ))
    }

    @Test("A track with no known duration still ends when MusicKit packs up")
    func recognizesEndWithoutDuration() {
        // 资料库歌曲的 duration 可能缺失, isNearEnd 因此恒为 false。
        #expect(!AppleMusicPlaybackEndPolicy.isNearEnd(
            duration: 0,
            playbackTime: 0,
            furthestObservedTime: 218
        ))
        #expect(AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
            playbackTime: 0,
            furthestObservedTime: 218,
            hasCurrentEntry: true
        ))
        #expect(AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
            playbackTime: 218,
            furthestObservedTime: 218,
            hasCurrentEntry: false
        ))
        #expect(AppleMusicPlaybackEndPolicy.shouldAdvance(
            hasObservedActivePlayback: true,
            isStopped: false,
            isPaused: true,
            wasPausedByUser: false,
            isPlaybackInterrupted: false,
            isNearEnd: false,
            clockResetAfterPlayback: true,
            stalledNearEndSampleCount: 0,
            stallSampleThreshold: 6
        ))
    }

    @Test("A known duration still ends on a clock reset near the end")
    func recognizesEndWithKnownDuration() {
        // 资料库与目录的时长差几秒、轮询没赶上最后几拍。
        #expect(AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
            playbackTime: 0,
            furthestObservedTime: 255,
            hasCurrentEntry: true,
            duration: 262.43
        ))
        #expect(AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
            playbackTime: 0,
            furthestObservedTime: 238,
            hasCurrentEntry: false,
            duration: 262.43
        ))
        // 短歌按 20 秒容差算。
        #expect(AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
            playbackTime: 0,
            furthestObservedTime: 41,
            hasCurrentEntry: true,
            duration: 60
        ))
        #expect(!AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
            playbackTime: 0,
            furthestObservedTime: 39,
            hasCurrentEntry: true,
            duration: 60
        ))
    }

    @Test("A pause held mid-track is not a terminal clock reset")
    func rejectsMidTrackPauseAsEnd() {
        #expect(!AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
            playbackTime: 96,
            furthestObservedTime: 96,
            hasCurrentEntry: true
        ))
        // 刚起播就被打断的一拍不能当成播完。
        #expect(!AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
            playbackTime: 0,
            furthestObservedTime: 2,
            hasCurrentEntry: false
        ))
        // 时长已知、播到一半暂停且时钟归零(外部打断): 不是播完。
        #expect(!AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
            playbackTime: 0,
            furthestObservedTime: 112.3,
            hasCurrentEntry: true,
            duration: 262.43
        ))
        #expect(!AppleMusicPlaybackEndPolicy.clockResetAfterPlayback(
            playbackTime: 112.3,
            furthestObservedTime: 112.3,
            hasCurrentEntry: false,
            duration: 262.43
        ))
        #expect(!AppleMusicPlaybackEndPolicy.shouldAdvance(
            hasObservedActivePlayback: true,
            isStopped: false,
            isPaused: true,
            wasPausedByUser: false,
            isPlaybackInterrupted: true,
            isNearEnd: false,
            clockResetAfterPlayback: true,
            stalledNearEndSampleCount: 0,
            stallSampleThreshold: 6
        ))
    }
}
