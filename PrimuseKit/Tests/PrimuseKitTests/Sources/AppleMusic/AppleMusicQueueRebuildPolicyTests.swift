import Foundation
import Testing
@testable import PrimuseKit

@Suite("Apple Music queue rebuild policy")
struct AppleMusicQueueRebuildPolicyTests {
    private let playerDomain = AppleMusicQueueRecoveryPolicy.musicPlayerErrorDomain

    @Test("A native pause, app pause or interruption prevents both playback and automatic recovery")
    func respectsPauseBeforeReplacement() {
        for (playing, paused, interrupted) in [(false, false, false), (true, true, false), (true, false, true)] {
            let intent = AppleMusicQueueRebuildPolicy.EditIntent(
                nativeIsPlaying: playing, pausedByUser: paused, interrupted: interrupted)
            var policy = AppleMusicQueueRebuildPolicy()
            let request = UUID()
            #expect(!intent.shouldPlay)
            let recovery = policy.decide(requestID: request, errorDomain: playerDomain, trigger: intent.trigger, at: 0)
            #expect(recovery == .rebuildOnNextPlay)
            #expect(!policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
        }
    }

    @Test("Only a fresh Play can undo a pause during queue replacement, even after repeated failures")
    func mostRecentCommandWinsDuringReplacement() {
        var intent = AppleMusicQueueRebuildPolicy.EditIntent(
            nativeIsPlaying: true, pausedByUser: false, interrupted: false)
        var policy = AppleMusicQueueRebuildPolicy()
        for attempt in 0..<AppleMusicQueueRebuildPolicy.maximumAutomaticRebuilds {
            let result = policy.decide(
                requestID: UUID(), errorDomain: playerDomain, trigger: intent.trigger, at: Double(attempt))
            #expect(result == .rebuildNow)
        }
        let request = UUID()
        intent.pause()
        #expect(!intent.shouldPlay)
        intent.requestPlay()
        #expect(intent.shouldPlay)
        let resume = policy.decide(requestID: request, errorDomain: playerDomain, trigger: intent.trigger, at: 12)
        #expect(resume == .rebuildNow)
        intent.pause()
        let lateError = policy.decide(requestID: request, errorDomain: playerDomain, trigger: intent.trigger, at: 13)
        #expect(lateError == .rebuildOnNextPlay)
        #expect(!intent.shouldPlay)
    }

    @Test("A repeated player error 6 gets one retry, then replaces the failed queue on Play")
    @MainActor
    func repeatedResumeFailureLeavesTheBrokenQueue() async {
        let error6 = NSError(domain: playerDomain, code: 6)
        var calls: [String] = []
        var policy = AppleMusicQueueRebuildPolicy()
        let request = UUID()
        do {
            try await AppleMusicQueueRecoveryPolicy.resumePlayback(
                hasCurrentEntry: true, canContinue: { true }, isPlaying: { false },
                play: { calls.append("play"); throw error6 },
                prepare: { calls.append("prepare") }, restorePosition: { calls.append("restore") },
                onRetry: { _ in }, waitBeforeRetry: {})
            Issue.record("A failed resume cannot report success")
        } catch {
            let decision = policy.decide(
                requestID: request, errorDomain: (error as NSError).domain, trigger: .resume, at: 1)
            #expect(decision == .rebuildNow)
        }
        #expect(calls == ["play", "prepare", "restore", "play"])
        #expect(!policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
        #expect(policy.resumesInPlace(requestID: UUID(), hasCurrentEntry: true))
    }

    @Test("A failed edit while playing rebuilds at once and the lost queue is not resumed in place")
    func rebuildsPlayingQueueAtOnce() {
        var policy = AppleMusicQueueRebuildPolicy()
        let request = UUID()
        let decision = policy.decide(
            requestID: request, errorDomain: playerDomain, trigger: .queueEdit(wasPlaying: true), at: 0
        )
        #expect(decision == .rebuildNow)
        #expect(!policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
    }

    @Test("A failed edit while paused waits for the next Play, which rebuilds")
    func pausedQueueWaitsForPlay() {
        var policy = AppleMusicQueueRebuildPolicy()
        let request = UUID()
        let editDecision = policy.decide(
            requestID: request, errorDomain: playerDomain, trigger: .queueEdit(wasPlaying: false), at: 0
        )
        #expect(editDecision == .rebuildOnNextPlay)
        #expect(!policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
        let resumeDecision = policy.decide(requestID: request, errorDomain: playerDomain, trigger: .resume, at: 1)
        #expect(resumeDecision == .rebuildNow)
    }

    @Test("Automatic rebuilds are bounded; Play still rebuilds past the bound")
    func boundsAutomaticRebuilds() {
        var policy = AppleMusicQueueRebuildPolicy()
        for attempt in 0..<AppleMusicQueueRebuildPolicy.maximumAutomaticRebuilds {
            let decision = policy.decide(
                requestID: UUID(), errorDomain: playerDomain,
                trigger: .queueEdit(wasPlaying: true), at: TimeInterval(attempt * 30)
            )
            #expect(decision == .rebuildNow)
        }
        let request = UUID()
        let pastBound = policy.decide(
            requestID: request, errorDomain: playerDomain, trigger: .queueEdit(wasPlaying: true), at: 100
        )
        #expect(pastBound == .rebuildOnNextPlay)
        let resumeDecision = policy.decide(requestID: request, errorDomain: playerDomain, trigger: .resume, at: 101)
        #expect(resumeDecision == .rebuildNow)
    }

    @Test("Rebuilds spread far apart do not add up")
    func oldRebuildsExpire() {
        var policy = AppleMusicQueueRebuildPolicy()
        for attempt in 0..<AppleMusicQueueRebuildPolicy.maximumAutomaticRebuilds {
            _ = policy.decide(
                requestID: UUID(), errorDomain: playerDomain,
                trigger: .queueEdit(wasPlaying: true), at: TimeInterval(attempt)
            )
        }
        let afterWindow = policy.decide(
            requestID: UUID(), errorDomain: playerDomain,
            trigger: .queueEdit(wasPlaying: true), at: 2 + AppleMusicQueueRebuildPolicy.window
        )
        #expect(afterWindow == .rebuildNow)
    }

    @Test("Errors outside the system player keep their path and leave the queue resumable")
    func otherErrorsKeepTheirPath() {
        var policy = AppleMusicQueueRebuildPolicy()
        let request = UUID()
        for trigger in [AppleMusicQueueRebuildPolicy.Trigger.queueEdit(wasPlaying: true), .resume] {
            let decision = policy.decide(
                requestID: request, errorDomain: NSURLErrorDomain, trigger: trigger, at: 0
            )
            #expect(decision == .keepErrorPath)
        }
        #expect(policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
    }

    @Test("Without a current entry there is nothing to resume in place")
    func missingCurrentEntryRebuilds() {
        let policy = AppleMusicQueueRebuildPolicy()
        #expect(!policy.resumesInPlace(requestID: UUID(), hasCurrentEntry: false))
        #expect(policy.resumesInPlace(requestID: UUID(), hasCurrentEntry: true))
    }

    @Test("A queue installed again after the loss resumes in place")
    func reinstalledQueueResumesInPlace() {
        var policy = AppleMusicQueueRebuildPolicy()
        let request = UUID()
        _ = policy.decide(
            requestID: request, errorDomain: playerDomain, trigger: .queueEdit(wasPlaying: false), at: 0
        )
        policy.recordInstalled(requestID: UUID())
        #expect(!policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
        policy.recordInstalled(requestID: request)
        #expect(policy.resumesInPlace(requestID: request, hasCurrentEntry: true))
    }

    @Test("Losing one request's queue does not affect a later request")
    func laterRequestResumesInPlace() {
        var policy = AppleMusicQueueRebuildPolicy()
        _ = policy.decide(
            requestID: UUID(), errorDomain: playerDomain, trigger: .queueEdit(wasPlaying: false), at: 0
        )
        #expect(policy.resumesInPlace(requestID: UUID(), hasCurrentEntry: true))
    }
}

@Suite("Apple Music library recovery")
struct AppleMusicLibraryRecoveryTests {
    private typealias Policy = AppleMusicQueueRecoveryPolicy
    private var prepareError: Policy.StartFailure {
        .preparing(NSError(domain: Policy.musicPlayerErrorDomain, code: 6))
    }

    @Test("A rejected copy gets one catalog attempt at the selected occurrence")
    @MainActor
    func catalogReplacementKeepsOccurrence() async throws {
        var items = (0..<980).map { "i.\($0)" }
        items[1] = items[435]
        let ids = items.map { _ in UUID() }
        var attempts: [String] = []
        var lookups = 0
        let result = try await Policy.startWithRecovery(
            items: items, index: 435, entryIDs: ids, source: .catalogBackedUserLibrary, canContinue: { true },
            start: { songs, index, occurrences in
                #expect(occurrences?[index] == ids[435])
                #expect(occurrences?.count == songs.count)
                attempts.append("\(songs.count)@\(songs[index])")
                if songs[index] == "i.435" { throw prepareError }
            },
            beforeRetry: { _ in },
            catalogItem: { song in
                #expect(song == "i.435")
                lookups += 1
                return "12345"
            }
        )
        #expect(result == .catalogItem)
        #expect(attempts == ["980@i.435", "1@i.435", "1@12345"])
        #expect(lookups == 1)
    }

    @Test("An unresolved queue neighbor need not change a playable library item")
    @MainActor
    func playableSelectedRow() async throws {
        let result = try await Policy.startWithRecovery(
            items: [1, 2], index: 1, entryIDs: nil, source: .catalogBackedUserLibrary, canContinue: { true },
            start: { songs, index, _ in
                #expect(songs[index] == 2)
                if songs.count > 1 { throw prepareError }
            },
            beforeRetry: { _ in }, catalogItem: { _ in Issue.record("Unexpected catalog request"); return nil }
        )
        #expect(result == .singleItem)
    }

    @Test("A missing or rejected substitute terminates with a skippable item failure", arguments: [false, true])
    @MainActor
    func exhaustedFallback(hasCatalogSong: Bool) async {
        var attempts = 0
        do {
            _ = try await Policy.startWithRecovery(
                items: ["i.a"], index: 0, entryIDs: nil, source: .catalogBackedUserLibrary, canContinue: { true },
                start: { _, _, _ in attempts += 1; throw prepareError },
                beforeRetry: { _ in }, catalogItem: { _ in hasCatalogSong ? "12345" : nil }
            )
            Issue.record("A failed preparation did not start playback")
        } catch Policy.StartFailure.rejectedLibraryItem(let error) {
            #expect((error as NSError).code == 6)
        } catch { Issue.record("Unexpected error \(error)") }
        #expect(attempts == (hasCatalogSong ? 3 : 2))
    }

    @Test("A pause or new request during lookup prevents the catalog start")
    @MainActor
    func staleCatalogResult() async {
        var active = true
        var attempts = 0
        do {
            _ = try await Policy.startWithRecovery(
                items: [1], index: 0, entryIDs: nil, source: .catalogBackedUserLibrary, canContinue: { active },
                start: { _, _, _ in attempts += 1; throw prepareError },
                beforeRetry: { _ in }, catalogItem: { _ in active = false; return 2 }
            )
            Issue.record("Stale request succeeded")
        } catch is CancellationError {
            #expect(attempts == 2)
        } catch { Issue.record("Unexpected error \(error)") }
    }

    @Test("Only an isolated catalog-backed library preparation error triggers catalog recovery")
    @MainActor
    func protectsOtherFailures() async {
        let auth = NSError(domain: NSURLErrorDomain, code: NSURLErrorUserAuthenticationRequired)
        let wrapped = NSError(domain: Policy.musicPlayerErrorDomain, code: 6, userInfo: [NSUnderlyingErrorKey: auth])
        let cases: [(AppleMusicPlaybackSource, Policy.StartFailure, Int)] = [
            (.catalogBackedUserLibrary, .preparing(wrapped), 1),
            (.catalogBackedUserLibrary, .playing(prepareError.underlyingError), 2),
            (.catalogBackedUserLibrary, .preparing(URLError(.notConnectedToInternet)), 1),
            (.catalog, prepareError, 2), (.subscriptionIndependentUserLibrary, prepareError, 2),
            (.unverifiedUserLibrary, prepareError, 2)
        ]
        for (source, failure, expected) in cases {
            var attempts = 0
            do {
                _ = try await Policy.startWithRecovery(
                    items: [1], index: 0, entryIDs: nil, source: source, canContinue: { true },
                    start: { _, _, _ in attempts += 1; throw failure },
                    beforeRetry: { _ in }, catalogItem: { _ in Issue.record("Unexpected lookup"); return nil }
                )
                Issue.record("Failed request succeeded")
            } catch Policy.StartFailure.rejectedLibraryItem {
                Issue.record("Unrelated failure bypassed repeat-one")
            } catch { #expect(attempts == expected) }
        }
    }

    @Test("A substitute needs a unique, different catalog identifier")
    func exactCatalogOnly() {
        #expect(Policy.catalogID(for: "i.a", explicitIDs: ["123"]) == "123")
        for ids: Set<String> in [[], ["123", "456"], ["i.b"], ["0"], ["-4"], ["001"]] {
            #expect(Policy.catalogID(for: "i.a", explicitIDs: ids) == nil)
        }
        #expect(Policy.catalogID(for: "123", explicitIDs: ["123"]) == nil)
    }

    @Test("Skip excludes only the failed occurrence, until a retry, with a fixed bound")
    func rejectedOccurrence() {
        var policy = AppleMusicStartFailureSkipPolicy()
        let ids = (0...AppleMusicStartFailureSkipPolicy.maximumSkips).map { _ in UUID() }
        policy.reject(ids[0])
        policy.recordStart()
        #expect(policy.excludes(ids[0]) && !policy.excludes(ids[1]))
        for id in ids.dropFirst() { policy.reject(id) }
        #expect(!policy.excludes(ids[0]))
        #expect(policy.excludes(ids[1]))
        policy.retry(ids[1])
        #expect(!policy.excludes(ids[1]))
    }
}

@Suite("Apple Music native queue return positions")
struct AppleMusicReturnPositionTests {
    @Test("Returning after several lock-screen skips restarts once and protects a concurrent edit")
    func backToRecentSong() {
        var clock = AppleMusicReturnPositionPolicy()
        let a = UUID(), b = UUID(), c = UUID()
        let samples = [(a, 48.0, 0.0), (b, 0.1, 1), (c, 0.2, 2), (b, 0.1, 3), (a, 52.72, 4)]
        let decisions = samples.map { id, time, uptime in
            clock.observe(entryID: id, time: time, at: uptime, crossfade: 0)
        }
        #expect(decisions == [false, false, false, false, true])
        #expect(clock.isCorrecting(a, at: 4.1))
        let stale = clock.observe(entryID: a, time: 52.9, at: 4.2, crossfade: 0)
        let acknowledged = clock.observe(entryID: a, time: 0.3, at: 4.5, crossfade: 0)
        #expect(!stale && !acknowledged)
        #expect(!clock.isCorrecting(a, at: 4.5))
        let manualSeek = clock.observe(entryID: a, time: 53, at: 5, crossfade: 0)
        #expect(!manualSeek)
    }

    @Test("Lock-screen skips can publish the entry before the old clock")
    func delayedTime() {
        let a = UUID(), b = UUID()
        var clock = AppleMusicReturnPositionPolicy()
        let samples: [(UUID, Double, Double, Bool)] = [
            (a, 48, 0, true), (b, 0, 1, false), (a, 53, 2, false), (a, 0, 2.5, true), (a, 53, 3, true)
        ]
        let decisions = samples.map { id, time, uptime, playing in
            clock.observe(entryID: id, time: time, at: uptime, crossfade: 0, isPlaying: playing)
        }
        #expect(decisions == [false, false, false, false, true])
    }

    @Test("Normal starts, crossfades, restored times, duplicate slots and stale observations stay intact")
    func preservesIntentionalPositions() {
        let a = UUID(), b = UUID()
        let cases: [(UUID, Double, Double, Double, Double)] = [
            (a, 48, 0.5, 2, 0), (a, 7, 7, 2, 8), (a, 48, 105, 2, 0),
            (UUID(), 48, 48, 2, 0), (a, 48, 48, 60, 0), (a, 48, .nan, 2, 0)
        ]
        for (id, old, time, uptime, fade) in cases {
            var clock = AppleMusicReturnPositionPolicy()
            let initial = clock.observe(entryID: a, time: old, at: 0, crossfade: fade)
            let next = clock.observe(entryID: b, time: 0.1, at: 1, crossfade: fade)
            let returned = clock.observe(entryID: id, time: time, at: uptime, crossfade: fade)
            let seek = clock.observe(entryID: id, time: old, at: uptime + 2, crossfade: fade)
            #expect(!initial && !next && !returned && !seek)
        }
    }
}
