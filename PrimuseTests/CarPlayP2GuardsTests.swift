@preconcurrency import CarPlay
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class CarPlayP2GuardsTests: XCTestCase {
    // MARK: - CP-04 #4: Idempotent observeLikeChanges() & generation guard

    func testObserveLikeChangesIsIdempotentAcrossRepeatedConnectsAndHonorsGeneration() async {
        let center = NotificationCenter()
        let delegate = CarPlaySceneDelegate()
        delegate.connectionGeneration = 1

        var refreshCount = 0
        let refreshed = expectation(description: "liked change triggers single refresh")
        refreshed.expectedFulfillmentCount = 1
        refreshed.assertForOverFulfill = true

        let connected: @MainActor (CarPlaySceneDelegate, Int) -> Bool = { d, gen in
            d.connectionGeneration == gen
        }

        // Simulate repeated didConnect without intervening didDisconnect.
        delegate.observeLikeChanges(
            generation: 1,
            notificationCenter: center,
            isConnectedCheck: connected,
            onRefresh: { _ in
                refreshCount += 1
                refreshed.fulfill()
            }
        )
        delegate.observeLikeChanges(
            generation: 1,
            notificationCenter: center,
            isConnectedCheck: connected,
            onRefresh: { _ in
                refreshCount += 1
                refreshed.fulfill()
            }
        )

        center.post(
            name: .primusePlaylistsDidChange,
            object: nil,
            userInfo: ["ids": [MusicLibrary.likedSongsPlaylistID]]
        )
        await fulfillment(of: [refreshed], timeout: 5.0)
        // Drain another turn to verify no duplicate observer fires.
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(refreshCount, 1, "Repeated observeLikeChanges must replace prior observer rather than duplicate it")

        // Generation bump (disconnect / reconnect) ignores stale callbacks.
        delegate.connectionGeneration = 2
        center.post(
            name: .primusePlaylistsDidChange,
            object: nil,
            userInfo: ["ids": [MusicLibrary.likedSongsPlaylistID]]
        )
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(refreshCount, 1, "Stale generation must not refresh after disconnect/reconnect")

        delegate.removeNotificationObservers()
    }

    // MARK: - CP-04 #3: safePop navigation lock serialization

    func testSafePopRespectsNavigationTransitionLockAndReleasesBeforeCompletion() async {
        let delegate = CarPlaySceneDelegate()
        delegate.connectionGeneration = 3
        let connected: @MainActor (CarPlaySceneDelegate, Int) -> Bool = { d, gen in
            d.connectionGeneration == gen
        }

        // Blocked when a Now Playing transition is already in flight.
        delegate.isNowPlayingTransitionInFlight = true
        var popCalls = 0
        XCTAssertFalse(delegate.safePop(
            label: "BlockedByNowPlaying",
            isConnectedCheck: connected,
            performPop: { _, _ in popCalls += 1 }
        ))
        XCTAssertEqual(popCalls, 0)
        delegate.isNowPlayingTransitionInFlight = false

        // Acquires navigationTransitionInFlight, blocks concurrent pop, and releases lock before completion.
        var savedCallback: (@Sendable (Bool, Error?) -> Void)?
        var completionSawUnlocked = false
        var completionCount = 0
        let completed = expectation(description: "safePop completion fires")

        let started = delegate.safePop(
            label: "LayoutPreset",
            isConnectedCheck: connected,
            performPop: { _, finish in
                popCalls += 1
                savedCallback = finish
            },
            completion: { [weak delegate] success in
                completionCount += 1
                completionSawUnlocked = success && (delegate?.navigationTransitionInFlight == false)
                completed.fulfill()
            }
        )
        XCTAssertTrue(started)
        XCTAssertTrue(delegate.navigationTransitionInFlight)

        // Concurrent pop while in flight is rejected.
        XCTAssertFalse(delegate.safePop(
            label: "DuplicatePop",
            isConnectedCheck: connected,
            performPop: { _, _ in popCalls += 1 }
        ))
        XCTAssertEqual(popCalls, 1)

        // Completing the pop releases the lock before running completion.
        savedCallback?(true, nil)
        await fulfillment(of: [completed], timeout: 5.0)
        XCTAssertFalse(delegate.navigationTransitionInFlight)
        XCTAssertEqual(completionCount, 1)
        XCTAssertTrue(completionSawUnlocked)
    }

    func testSafePopStaleGenerationCompletionDoesNotUnlockNewerTransition() async {
        let delegate = CarPlaySceneDelegate()
        delegate.connectionGeneration = 3
        let connected: @MainActor (CarPlaySceneDelegate, Int) -> Bool = { d, gen in
            d.connectionGeneration == gen
        }

        var staleFinish: (@Sendable (Bool, Error?) -> Void)?
        var staleCompletionCalled = false
        XCTAssertTrue(delegate.safePop(
            label: "Gen3Pop",
            isConnectedCheck: connected,
            performPop: { _, finish in staleFinish = finish },
            completion: { _ in staleCompletionCalled = true }
        ))
        XCTAssertTrue(delegate.navigationTransitionInFlight)

        // Reconnect increments generation to 4 and a new transition starts on generation 4.
        delegate.connectionGeneration = 4
        delegate.navigationTransitionInFlight = true

        // Late completion from generation 3 must NOT clear generation 4's lock or fire completion.
        staleFinish?(true, nil)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(delegate.navigationTransitionInFlight)
        XCTAssertFalse(staleCompletionCalled)
    }

    // MARK: - CP-04 #1: Async playlist playback lookup hijack prevention

    func testGuardedPlaybackLookupDropsSupersededDisconnectedAndStaleTokenResults() async {
        let delegate = CarPlaySceneDelegate()
        let player = AudioPlayerService()
        delegate.connectionGeneration = 10
        let connected: @MainActor (CarPlaySceneDelegate, Int) -> Bool = { d, gen in
            d.connectionGeneration == gen
        }

        var delivered: [String] = []
        var resumeFirst: CheckedContinuation<String, Never>?
        let firstStarted = expectation(description: "first lookup suspended")

        // Start lookup A, then supersede with lookup B before A completes.
        delegate.performGuardedPlaybackLookup(
            player: player,
            isConnectedCheck: connected,
            lookup: {
                await withCheckedContinuation { continuation in
                    resumeFirst = continuation
                    firstStarted.fulfill()
                }
            },
            onResult: { _, value in delivered.append(value) }
        )
        let firstTask = delegate.nowPlayingPresentationTask
        await fulfillment(of: [firstStarted], timeout: 5.0)

        delegate.performGuardedPlaybackLookup(
            player: player,
            isConnectedCheck: connected,
            lookup: { "playlist-B" },
            onResult: { _, value in delivered.append(value) }
        )
        await delegate.nowPlayingPresentationTask?.value
        resumeFirst?.resume(returning: "playlist-A")
        await firstTask?.value
        XCTAssertEqual(delivered, ["playlist-B"])

        // Disconnecting (generation bump) while lookup C is in flight prevents hijack.
        var resumeDisconnected: CheckedContinuation<String, Never>?
        let disconnectStarted = expectation(description: "disconnect lookup suspended")
        delegate.performGuardedPlaybackLookup(
            player: player,
            isConnectedCheck: connected,
            lookup: {
                await withCheckedContinuation { continuation in
                    resumeDisconnected = continuation
                    disconnectStarted.fulfill()
                }
            },
            onResult: { _, value in delivered.append(value) }
        )
        let disconnectTask = delegate.nowPlayingPresentationTask
        await fulfillment(of: [disconnectStarted], timeout: 5.0)
        delegate.connectionGeneration = 11
        resumeDisconnected?.resume(returning: "playlist-C")
        await disconnectTask?.value
        XCTAssertEqual(delivered, ["playlist-B"])

        // Player queueRequestToken mutation while lookup D is in flight prevents hijack.
        var resumeStaleToken: CheckedContinuation<String, Never>?
        let tokenStarted = expectation(description: "token lookup suspended")
        delegate.performGuardedPlaybackLookup(
            player: player,
            isConnectedCheck: connected,
            lookup: {
                await withCheckedContinuation { continuation in
                    resumeStaleToken = continuation
                    tokenStarted.fulfill()
                }
            },
            onResult: { _, value in delivered.append(value) }
        )
        let tokenTask = delegate.nowPlayingPresentationTask
        await fulfillment(of: [tokenStarted], timeout: 5.0)
        player.queueRequestToken &+= 1
        resumeStaleToken?.resume(returning: "playlist-D")
        await tokenTask?.value
        XCTAssertEqual(delivered, ["playlist-B"])
    }

    // MARK: - CP-04 #2: Podcast playback failure alert & opensNowPlayingAfterSelection

    func testPresentPlaybackResultSurfacesFailureAlertAndHonorsOpensNowPlayingSetting() async {
        let delegate = CarPlaySceneDelegate()
        let player = AudioPlayerService()
        delegate.connectionGeneration = 5
        let connected: @MainActor (CarPlaySceneDelegate, Int) -> Bool = { d, gen in
            d.connectionGeneration == gen
        }

        // Case 1: start returns false (e.g., remembered podcast queue empty/failed) -> alert, no Now Playing push.
        var alerts: [String] = []
        var pushes = 0
        delegate.presentPlaybackResult(
            failureTitle: "Failed Episode",
            player: player,
            pollTimeout: 0.05,
            isConnectedCheck: connected,
            opensNowPlaying: true,
            onPushNowPlaying: { _ in pushes += 1 },
            onFailureAlert: { _, title in alerts.append(title) },
            start: { _ in false }
        )
        await delegate.nowPlayingPresentationTask?.value
        XCTAssertEqual(alerts, ["Failed Episode"])
        XCTAssertEqual(pushes, 0)

        // Case 2: start returns true but playback never starts (offline failure) -> alert after poll timeout.
        delegate.presentPlaybackResult(
            failureTitle: "Offline Episode",
            player: player,
            pollTimeout: 0.05,
            isConnectedCheck: connected,
            opensNowPlaying: true,
            onPushNowPlaying: { _ in pushes += 1 },
            onFailureAlert: { _, title in alerts.append(title) },
            start: { _ in true }
        )
        await delegate.nowPlayingPresentationTask?.value
        XCTAssertEqual(alerts, ["Failed Episode", "Offline Episode"])
        XCTAssertEqual(pushes, 0)

        // Case 3: playback becomes loading, opensNowPlaying == false -> no push, no alert.
        player.isLoading = true
        delegate.presentPlaybackResult(
            failureTitle: "Quiet Episode",
            player: player,
            pollTimeout: 0.05,
            isConnectedCheck: connected,
            opensNowPlaying: false,
            onPushNowPlaying: { _ in pushes += 1 },
            onFailureAlert: { _, title in alerts.append(title) },
            start: { _ in true }
        )
        await delegate.nowPlayingPresentationTask?.value
        XCTAssertEqual(pushes, 0)
        XCTAssertEqual(alerts.count, 2)

        // Case 4: playback loading, opensNowPlaying == true -> pushes Now Playing.
        delegate.presentPlaybackResult(
            failureTitle: "Auto Open Episode",
            player: player,
            pollTimeout: 0.05,
            isConnectedCheck: connected,
            opensNowPlaying: true,
            onPushNowPlaying: { _ in pushes += 1 },
            onFailureAlert: { _, title in alerts.append(title) },
            start: { _ in true }
        )
        await delegate.nowPlayingPresentationTask?.value
        XCTAssertEqual(pushes, 1)
        XCTAssertEqual(alerts.count, 2)
    }

    // MARK: - WG-05: widgetTimelineSignature reflects playbackRate changes

    func testWidgetTimelineSignatureChangesWhenPlaybackRateChanges() {
        let normal = PlaybackState(
            currentSongID: "book-1", songTitle: "Ch 1", isPlaying: true,
            currentTime: 30, duration: 600, playbackRate: 1.0
        )
        let fast = PlaybackState(
            currentSongID: "book-1", songTitle: "Ch 1", isPlaying: true,
            currentTime: 30, duration: 600, playbackRate: 1.5
        )
        XCTAssertNotEqual(
            AudioPlayerService.widgetTimelineSignature(for: normal),
            AudioPlayerService.widgetTimelineSignature(for: fast)
        )
    }

    func testWidgetPlaybackClockRatePinsLiveRadioAndNonPodcastSystemAudioToUnity() {
        let player = AudioPlayerService()
        let originalOutputMode = player.playbackSettings.outputMode
        let originalRate = player.playbackSettings.playbackRate
        defer {
            player.playbackSettings.outputMode = originalOutputMode
            player.playbackSettings.playbackRate = originalRate
        }
        player.playbackSettings.outputMode = .effects
        player.playbackSettings.playbackRate = 1.5

        player.playbackKind = .track
        player.isSystemAudioPlaybackActive = false
        XCTAssertEqual(player.widgetPlaybackClockRate, 1.5, accuracy: 0.001)

        player.isSystemAudioPlaybackActive = true
        XCTAssertEqual(player.widgetPlaybackClockRate, 1.0, accuracy: 0.001)

        player.isSystemAudioPlaybackActive = false
        player.playbackKind = .liveRadio
        XCTAssertEqual(player.widgetPlaybackClockRate, 1.0, accuracy: 0.001)
    }

    func testPlayShelfEntryCancelsPreviousPendingPlaybackLookup() {
        let delegate = CarPlaySceneDelegate()
        let priorTask = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        delegate.nowPlayingPresentationTask = priorTask
        let priorID = UUID()
        delegate.nowPlayingPresentationRequestID = priorID

        delegate.playShelfEntry("book-1", podcast: false, title: "Book 1")
        XCTAssertTrue(priorTask.isCancelled)
        XCTAssertNotEqual(delegate.nowPlayingPresentationRequestID, priorID)
        XCTAssertNotNil(delegate.nowPlayingPresentationTask)
        delegate.nowPlayingPresentationTask?.cancel()
    }

    // MARK: - CarPlay keyboard search

    func testKeyboardSearchGatingRequiresIOS27AndUnrestrictedKeyboard() {
        XCTAssertFalse(CarPlaySearchPresentationPolicy.shouldUseKeyboardSearch(
            supportsAudioSearchTemplate: false,
            limitedUserInterfaces: []
        ))
        XCTAssertFalse(CarPlaySearchPresentationPolicy.shouldUseKeyboardSearch(
            supportsAudioSearchTemplate: false,
            limitedUserInterfaces: .keyboard
        ))
        XCTAssertTrue(CarPlaySearchPresentationPolicy.shouldUseKeyboardSearch(
            supportsAudioSearchTemplate: true,
            limitedUserInterfaces: []
        ))
        XCTAssertTrue(CarPlaySearchPresentationPolicy.shouldUseKeyboardSearch(
            supportsAudioSearchTemplate: true,
            limitedUserInterfaces: .lists
        ))
        XCTAssertFalse(CarPlaySearchPresentationPolicy.shouldUseKeyboardSearch(
            supportsAudioSearchTemplate: true,
            limitedUserInterfaces: .keyboard
        ))
        XCTAssertFalse(CarPlaySearchPresentationPolicy.shouldUseKeyboardSearch(
            supportsAudioSearchTemplate: true,
            limitedUserInterfaces: [.keyboard, .lists]
        ))
    }

    func testSessionConfigurationUpdatesKeyboardRestrictionAndIgnoresStaleConfig() {
        let delegate = CarPlaySceneDelegate()
        let activeConfig = CPSessionConfiguration(delegate: delegate)
        let staleConfig = CPSessionConfiguration(delegate: delegate)
        delegate.sessionConfiguration = activeConfig
        delegate.limitedUserInterfaces = []

        XCTAssertTrue(delegate.shouldUseKeyboardSearch(supportsAudioSearchTemplate: true))

        delegate.sessionConfiguration(activeConfig, limitedUserInterfacesChanged: .keyboard)
        XCTAssertFalse(delegate.shouldUseKeyboardSearch(supportsAudioSearchTemplate: true))

        // Stale configuration callback must not overwrite current restriction state.
        delegate.sessionConfiguration(staleConfig, limitedUserInterfacesChanged: [])
        XCTAssertFalse(delegate.shouldUseKeyboardSearch(supportsAudioSearchTemplate: true))

        delegate.sessionConfiguration(activeConfig, limitedUserInterfacesChanged: .lists)
        XCTAssertTrue(delegate.shouldUseKeyboardSearch(supportsAudioSearchTemplate: true))
    }

    func testKeyboardSearchEmptyQueryShowsRecentsAndSelectingRecentDispatchesQuery() throws {
        var selectedRecents: [String] = []
        let coordinator = CarPlayKeyboardSearchCoordinator(
            isConnected: { $0 == 1 },
            recentQueries: { ["  Jazz ", "", "Jazz", "Rock", "Classical"] },
            searchEntries: { _ in XCTFail("Empty query must not scan the catalog"); return [] },
            maximumItemCount: { 2 },
            debounceDuration: .zero,
            onSelectEntry: { _, _ in XCTFail("Recent selection must not trigger song playback") },
            onSelectRecentQuery: { selectedRecents.append($0) }
        )
        let template = coordinator.makeSearchTemplate(generation: 1)
        var results = [[CPListItem]]()
        coordinator.searchTemplate(template, updatedSearchText: "   ") { results.append($0) }
        XCTAssertEqual(results.map { $0.compactMap(\.text) }, [["Jazz", "Rock"]])
        let selected = try XCTUnwrap(results.first?.last)
        var completions = 0
        coordinator.searchTemplate(template, selectedResult: selected) { completions += 1 }
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(selectedRecents, ["Rock"])
    }

    func testKeyboardSearchFreshestQueryWinsAndPlaysExactDisplayedSong() async throws {
        let slowStarted = expectation(description: "First query starts")
        let slowReturned = expectation(description: "First query returns late")
        var resumeFirst: CheckedContinuation<Void, Never>?
        let fresh = ["A", "B"].map {
            Song(id: $0, title: "Same title", artistName: $0, fileFormat: .flac, filePath: "/\($0)", sourceID: "test")
        }
        var played: [String] = []
        let coordinator = CarPlayKeyboardSearchCoordinator(
            isConnected: { $0 == 7 },
            recentQueries: { ["Jazz"] },
            searchEntries: { query in
                if query == "slow" {
                    await withCheckedContinuation { resumeFirst = $0; slowStarted.fulfill() }
                    slowReturned.fulfill()
                    return []
                }
                return fresh
            },
            maximumItemCount: { 10 },
            debounceDuration: .zero,
            onSelectEntry: { entries, index in played.append(entries[index].id) },
            onSelectRecentQuery: { _ in XCTFail("Stale selection") }
        )
        let template = coordinator.makeSearchTemplate(generation: 7)
        var stale: CPListItem?
        coordinator.searchTemplate(template, updatedSearchText: "") { stale = $0.first }
        var events = [[CPListItem]]()
        coordinator.searchTemplate(template, updatedSearchText: "slow") { events.append($0) }
        await fulfillment(of: [slowStarted], timeout: 5)
        let freshDone = expectation(description: "Second query completes")
        coordinator.searchTemplate(template, updatedSearchText: "fresh") {
            events.append($0)
            freshDone.fulfill()
        }
        await fulfillment(of: [freshDone], timeout: 5)
        resumeFirst?.resume()
        await fulfillment(of: [slowReturned], timeout: 5)
        XCTAssertEqual(events.map(\.count), [0, 2])
        let selected = try XCTUnwrap(events.last?.last)
        var completions = 0
        coordinator.searchTemplate(template, selectedResult: try XCTUnwrap(stale)) { completions += 1 }
        coordinator.searchTemplate(template, selectedResult: selected) { completions += 1 }
        XCTAssertEqual(played, ["B"])
        XCTAssertEqual(completions, 2)
    }

    func testKeyboardSearchPopAndDisconnectEachFlushPendingCallbackExactlyOnce() async {
        let coordinator = CarPlayKeyboardSearchCoordinator(
            isConnected: { $0 == 4 }, recentQueries: { [] },
            searchEntries: { _ in XCTFail("Cancelled before lookup"); return [] },
            onSelectEntry: { _, _ in XCTFail("Disconnected") },
            onSelectRecentQuery: { _ in XCTFail("Disconnected") }
        )
        let first = coordinator.makeSearchTemplate(generation: 4)
        let second = coordinator.makeSearchTemplate(generation: 4)
        var events: [String] = []
        coordinator.searchTemplate(first, updatedSearchText: "one") {
            XCTAssertTrue($0.isEmpty)
            events.append("one")
        }
        coordinator.searchTemplate(second, updatedSearchText: "two") {
            XCTAssertTrue($0.isEmpty)
            events.append("two")
        }
        coordinator.unregister(second)
        XCTAssertEqual(events, ["two"])
        XCTAssertEqual(coordinator.activeSessionCount, 1)
        coordinator.invalidateAll()
        XCTAssertEqual(coordinator.activeSessionCount, 0)
        coordinator.searchTemplate(first, updatedSearchText: "late") {
            XCTAssertTrue($0.isEmpty)
            events.append("late")
        }
        await Task.yield()
        XCTAssertEqual(events, ["two", "one", "late"])
    }
}
