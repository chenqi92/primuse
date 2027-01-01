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

    // MARK: - Server results in the keyboard search

    private func song(_ id: String) -> Song {
        Song(id: id, title: "Title \(id)", artistName: "Artist \(id)", fileFormat: .flac, filePath: "/songs/\(id).flac", sourceID: "nd")
    }

    private func hit(_ id: String) -> ServerSearchHit {
        ServerSearchHit(song: song(id), sourceName: "Home Server", sourceType: .navidrome)
    }

    private func results(of coordinator: CarPlayKeyboardSearchCoordinator, _ template: CPSearchTemplate, _ text: String) async -> [CPListItem] {
        await withCheckedContinuation { continuation in
            coordinator.searchTemplate(template, updatedSearchText: text) { continuation.resume(returning: $0) }
        }
    }

    func testKeyboardSearchPutsServerHitsAfterLocalOnesAndQueuesThemApart() async throws {
        var local: ([String], Int)?
        var remote: ([String], Int)?
        var asked: [Bool] = []
        let coordinator = CarPlayKeyboardSearchCoordinator(
            isConnected: { $0 == 1 }, recentQueries: { [] },
            searchEntries: { _ in [self.song("A"), self.song("B")] },
            allowsServerResults: { true },
            searchServer: { _, besideLocalMatches in
                asked.append(besideLocalMatches)
                return ["B", "C", "C", "D", "E"].map(self.hit)
            },
            maximumItemCount: { 4 }, debounceDuration: .zero,
            onSelectEntry: { local = ($0.map(\.id), $1) },
            onSelectServerEntry: { remote = ($0.map(\.id), $1) },
            onSelectRecentQuery: { _ in }
        )
        let template = coordinator.makeSearchTemplate(generation: 1)
        let items = await results(of: coordinator, template, "title")
        XCTAssertEqual(items.map(\.text), ["Title A", "Title B", "Title C", "Title D"], "local first, no repeats, within the limit")
        XCTAssertEqual(items.last?.detailText, "Artist D · Home Server")
        XCTAssertEqual(asked, [true])
        coordinator.searchTemplate(template, selectedResult: try XCTUnwrap(items.last)) {}
        XCTAssertEqual(remote?.0, ["C", "D"])
        XCTAssertEqual(remote?.1, 1)
        XCTAssertNil(local)
        coordinator.searchTemplate(template, selectedResult: items[1]) {}
        XCTAssertEqual(local?.0, ["A", "B"], "playing a local match never runs on into server results")
        XCTAssertEqual(local?.1, 1)
    }

    func testKeyboardSearchAsksTheServerOnlyWithRoomLeftAndTheKeyboardAllowed() async {
        var allowed = true
        var limit = 1
        var asked = 0
        var restrictsWhileAsking = false
        let coordinator = CarPlayKeyboardSearchCoordinator(
            isConnected: { $0 == 1 }, recentQueries: { [] },
            searchEntries: { _ in [self.song("A")] },
            allowsServerResults: { allowed },
            searchServer: { _, _ in
                asked += 1
                if restrictsWhileAsking { allowed = false }
                return [self.hit("C")]
            },
            maximumItemCount: { limit }, debounceDuration: .zero,
            onSelectEntry: { _, _ in }, onSelectRecentQuery: { _ in }
        )
        let template = coordinator.makeSearchTemplate(generation: 1)
        var items = await results(of: coordinator, template, "full")
        XCTAssertEqual(items.map(\.text), ["Title A"])
        limit = 10
        allowed = false
        items = await results(of: coordinator, template, "restricted")
        XCTAssertEqual(items.map(\.text), ["Title A"])
        XCTAssertEqual(asked, 0)
        allowed = true
        restrictsWhileAsking = true
        items = await results(of: coordinator, template, "restricted on the way")
        XCTAssertEqual(items.map(\.text), ["Title A"], "local matches stay when the keyboard is taken away")
        XCTAssertEqual(asked, 1)
    }

    func testKeyboardSearchDropsServerHitsOfAnOlderQuery() async {
        let asking = expectation(description: "the first query asks the server")
        let returned = expectation(description: "the first query comes back late")
        var resumeFirst: CheckedContinuation<Void, Never>?
        var wasCancelled: Bool?
        let coordinator = CarPlayKeyboardSearchCoordinator(
            isConnected: { $0 == 1 }, recentQueries: { [] }, searchEntries: { _ in [] },
            allowsServerResults: { true },
            searchServer: { query, _ in
                guard query == "old" else { return [self.hit("new")] }
                await withCheckedContinuation { resumeFirst = $0; asking.fulfill() }
                wasCancelled = Task.isCancelled
                returned.fulfill()
                return [self.hit("old")]
            },
            maximumItemCount: { 10 }, debounceDuration: .zero,
            onSelectEntry: { _, _ in }, onSelectRecentQuery: { _ in }
        )
        let template = coordinator.makeSearchTemplate(generation: 1)
        var events: [[String?]] = []
        coordinator.searchTemplate(template, updatedSearchText: "old") { events.append($0.map(\.text)) }
        await fulfillment(of: [asking], timeout: 5)
        let items = await results(of: coordinator, template, "new")
        resumeFirst?.resume()
        await fulfillment(of: [returned], timeout: 5)
        XCTAssertEqual(items.map(\.text), ["Title new"])
        XCTAssertEqual(events, [[]], "the older query answers once, with nothing")
        XCTAssertEqual(wasCancelled, true)
    }

    func testServerSearchAsksOnlyNavidromeAndSubsonicAndNeverWhileOffline() async {
        let types: [MusicSourceType] = [.navidrome, .subsonic, .airsonic, .gonic, .jellyfin, .plex, .smb]
        let sources = types.map { MusicSource(id: $0.rawValue, name: $0.rawValue, type: $0, isEnabled: true) }
        let asked = CarPlayServerSearch.sources(in: sources)
        XCTAssertEqual(asked.map(\.type), [.navidrome, .subsonic])
        // 加在 `start` 之前的这一步不绕过开关:只有各自开了服务器搜索的才会真的去问。
        XCTAssertTrue(ServerSearchAvailabilityPolicy.activeSearchableSources(in: asked, featureEnabled: false).isEmpty)
        XCTAssertEqual(ServerSearchAvailabilityPolicy.activeSearchableSources(
            in: asked, featureEnabled: false, sourceOverridesRawValue: "subsonic=1"
        ).map(\.type), [.subsonic])

        let search = CarPlayServerSearch()
        let none = await search.hits(besideLocalMatches: false, isOffline: true) { _ in XCTFail("nothing is asked offline") }
        XCTAssertTrue(none.isEmpty)

        let connector = CarPlayStubServer(songs: [song("C"), song("known")])
        let found = await search.hits(
            besideLocalMatches: true, isOffline: false, wait: .seconds(30), service: ServerSongSearchService(debounce: .zero)
        ) { service in
            service.search(
                query: "c", sources: CarPlayServerSearch.sources(in: sources),
                connectorProvider: { _ in connector }, isLocalSongIndexed: { $0.id == "known" }
            )
        }
        XCTAssertEqual(found.map(\.song.id), ["C"], "songs already in the library are left to the local results")
    }

    /// 没开服务器搜索的人一点也不等;服务器不答时,有本地结果的搜索接下来不再等它。
    func testServerSearchDoesNotKeepLocalMatchesWaiting() async {
        let search = CarPlayServerSearch()
        let navidrome = MusicSource(id: "nd", name: "Home Server", type: .navidrome, isEnabled: true)
        var asked = 0
        func ask(besideLocalMatches: Bool, sources: [MusicSource], wait: Duration) async -> [ServerSearchHit] {
            await search.hits(
                besideLocalMatches: besideLocalMatches, isOffline: false, wait: wait,
                service: ServerSongSearchService(debounce: .seconds(600))
            ) { service in
                asked += 1
                service.search(query: "c", sources: sources, connectorProvider: { _ in nil }, isLocalSongIndexed: { _ in false })
            }
        }
        // 没有开着的来源:立刻回来,不把等的时间用掉。
        let started = ContinuousClock.now
        var hits = await ask(besideLocalMatches: true, sources: [], wait: .seconds(5))
        XCTAssertTrue(hits.isEmpty)
        XCTAssertTrue(ContinuousClock.now - started < .seconds(5), "a search without server sources does not wait")
        // 到时间没有答案。
        hits = await ask(besideLocalMatches: true, sources: [navidrome], wait: .zero)
        XCTAssertTrue(hits.isEmpty)
        XCTAssertEqual(asked, 2)
        hits = await ask(besideLocalMatches: true, sources: [navidrome], wait: .zero)
        XCTAssertEqual(asked, 2, "local matches do not wait for it again right away")
        hits = await ask(besideLocalMatches: false, sources: [navidrome], wait: .zero)
        XCTAssertEqual(asked, 3, "with nothing local it is still worth asking")
    }
}

private actor CarPlayStubServer: ServerSongSearchingConnector {
    let sourceID = "navidrome"
    let songs: [Song]
    init(songs: [Song]) { self.songs = songs }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func streamingURL(for path: String) async throws -> URL? { nil }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func imageURL(for path: String) async throws -> URL? { nil }
    func searchServerSongs(query: String, limit: Int) async throws -> [Song] { songs }
}
