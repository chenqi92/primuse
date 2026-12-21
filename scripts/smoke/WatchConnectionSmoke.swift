import Foundation
import SwiftUI

/* PRODUCTION_STORE */

// The probe runs on macOS with no live WCSession, audio session or App Group.
final class UIImage: Sendable {
    init() {}
    init?(data: Data) { if data.isEmpty { return nil } }
}
@MainActor final class WCSession {
    enum Activation { case activated }
    let activationState = Activation.activated
    let hasContentPending = false
    var receivedApplicationContext: [String: Any] = [:]
    var isReachable = false
    var sent = 0
    var reply: [String: Any] = [:]
    func sendMessage(_ request: [String: Any], replyHandler: @Sendable ([String: Any]) -> Void,
                     errorHandler: ((Error) -> Void)?) {
        precondition(request["command"] as? String == "latestWidgetState")
        sent += 1
        replyHandler(reply)
    }
}
@MainActor enum WatchWidgetAvailability {
    static var reports = 0
    static func report(to session: WCSession?) { reports += 1 }
}
@MainActor enum SharedNowPlayingState {
    static var lastPhoneAnchor: TimeInterval = 0
}
struct WatchOfflineFile {}
final class WatchOfflinePlayer {
    var current: WatchOfflineFile?
    var isPlaying = false
    var currentTime: TimeInterval = 0
    let lyrics: [String] = []
    func stop() { current = nil }
}
enum WatchOfflineLyric {
    static func visibleLines(_ lines: [String], at time: TimeInterval) -> (current: String, next: String) { ("", "") }
}

extension WatchPlayerStore {
    private var canSendRealtimeCommand: Bool { true }
    private func activateSessionIfNeeded() {}
    private func requestCurrentState() {}
    private func refreshOfflineFilesIfNeeded() {}
    private func recordWrite(_ cover: CoverUpdate?) { Self.writes.append(cover) }
    private static var writes: [CoverUpdate?] = []

    func checkDelayedPause() async {
        guard let session else { preconditionFailure() }
        session.isReachable = true
        let before = Self.writes.count
        var playing: [String: Any] = ["type": "state", "songID": "late", "isPlaying": true,
                                      "currentTimeAnchor": Date().timeIntervalSince1970 - 160]
        var pause = playing
        pause["isPlaying"] = false
        pause["currentTimeAnchor"] = Date().timeIntervalSince1970 - 10
        // The most recent context can be available even if only the earlier playback callback ran.
        session.receivedApplicationContext = pause
        receivePhoneState(playing)
        for _ in 0..<100 where !stateDelivery.isIdle { await Task.yield() }
        precondition(session.sent == 0 && lastComplicationKey?.isPlaying == false && Self.writes.count == before + 1)
        let newer = WatchPlayerStore()
        guard let phone = newer.session else { preconditionFailure() }
        phone.isReachable = true
        phone.reply = pause
        newer.receivePhoneState(playing)
        for _ in 0..<100 where !newer.stateDelivery.isIdle { await Task.yield() }
        precondition(phone.sent == 1 && newer.lastComplicationKey?.isPlaying == false)
        precondition(newer.songID.isEmpty && newer.tickerTaskInterval == nil)
        playing["currentTimeAnchor"] = Date().timeIntervalSince1970 - 8
        newer.receivePhoneState(playing)
        for _ in 0..<100 where !newer.stateDelivery.isIdle { await Task.yield() }
        precondition(phone.sent == 1 && newer.lastComplicationKey?.isPlaying == true)
        var check = DelayedWatchPlayback()
        let now = Date()
        phone.reply = pause
        let snapshot = ContextSnapshot(playing)
        for seconds in [0.0, 10, 11] {
            precondition(!check.replaceIfStale(snapshot, session: phone, now: now.addingTimeInterval(seconds)) { _ in
                preconditionFailure("An older response must not replace a newer song")
            })
            precondition(phone.sent == (seconds == 0 ? 1 : 2))
        }
    }

    func checkPriorityDelivery() async {
        setActive(true)
        setActive(false)
        let sent = Date().timeIntervalSince1970 - 15
        var payload: [String: Any] = [
            "complicationState": true, "type": "state", "songID": "new", "isPlaying": false,
            "duration": 240.0, "currentTime": 18.0, "currentTimeAnchor": sent, "coverJPEG": Data([1])
        ]
        let before = Self.writes.count
        self.session(WCSession(), didReceiveUserInfo: ["complicationState": true])
        precondition(prepareToFinishConnectivityRefresh() && Self.writes.count == before)
        // A late transfer after relaunch must not replace a newer App Group snapshot.
        SharedNowPlayingState.lastPhoneAnchor = sent + 1
        applyContext(ContextSnapshot(payload), cover: .clear)
        precondition(Self.writes.count == before)
        SharedNowPlayingState.lastPhoneAnchor = 0
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        complicationTask = Task { for await _ in stream {} }
        self.session(WCSession(), didReceiveUserInfo: payload)
        precondition(!prepareToFinishConnectivityRefresh())
        for _ in 0..<100 where Self.writes.count == before { await Task.yield() }
        precondition(lastComplicationKey?.songID == "new" && lastComplicationKey?.isPlaying == false)
        precondition(lastComplicationPosition == 18 && !prepareToFinishConnectivityRefresh())
        continuation.finish()
        for _ in 0..<100 where !prepareToFinishConnectivityRefresh() { await Task.yield() }
        precondition(prepareToFinishConnectivityRefresh() && Self.writes.count == before + 1)
        // A matching applicationContext carries the same JPEG. Do not reload or lose it.
        applyContext(ContextSnapshot(payload), cover: .jpeg(Data([1]), decoded: UIImage()))
        payload["currentTimeAnchor"] = sent - 1
        payload["isPlaying"] = true
        applyContext(ContextSnapshot(payload), cover: .unchanged)
        payload["songID"] = "old"
        applyContext(ContextSnapshot(payload), cover: .clear)
        precondition(Self.writes.count == before + 1 && songID.isEmpty && tickerTaskInterval == nil)
        setActive(true)
        precondition(songID == "new" && !isPlaying && currentTime == 18 && coverImage != nil)
        setActive(false)
        payload["songID"] = "new"
        payload["currentTimeAnchor"] = sent + 1
        payload["playbackRate"] = 1.5
        let resumed = ContextSnapshot(payload)
        applyContext(resumed, cover: .unchanged)
        precondition(abs((lastComplicationPosition ?? 0) - (sent + 1 - 18 / 1.5)) < 0.01)
        precondition(resumed.elapsed(at: sent + 10, playing: true, position: 18) == 31.5)
        precondition(resumed.elapsed(at: sent + 10, playing: false, position: 18) == 18)
        precondition(Self.writes.count == before + 2 && tickerTaskInterval == nil)
        // The phone can send the same empty JPEG in the context, userInfo and a retry.
        for _ in 0..<3 { applyContext(resumed, cover: .clear) }
        precondition(Self.writes.count == before + 3)
        guard case .clear = Self.writes.last ?? nil else { preconditionFailure("Cover not cleared") }
        // A wake can deliver the paused context without a delegate callback.
        session?.receivedApplicationContext = payload
        precondition(prepareToFinishConnectivityRefresh())
        payload["isPlaying"] = false
        payload["currentTimeAnchor"] = sent + 2
        payload["coverJPEG"] = Data()
        session?.receivedApplicationContext = payload
        precondition(!prepareToFinishConnectivityRefresh())
        for _ in 0..<100 where !prepareToFinishConnectivityRefresh() { await Task.yield() }
        precondition(prepareToFinishConnectivityRefresh() && Self.writes.count == before + 4)
        precondition(lastComplicationKey?.isPlaying == false && songID == "new" && tickerTaskInterval == nil)
        payload["isPlaying"] = true
        payload["currentTimeAnchor"] = sent + 1
        session?.receivedApplicationContext = payload
        precondition(prepareToFinishConnectivityRefresh() && Self.writes.count == before + 4)
        setActive(true)
        precondition(coverImage == nil && !isPlaying)
        setActive(false)
    }

    func checkPresentation() {
        let initialReports = WatchWidgetAvailability.reports
        func snapshot(_ id: String, loading: Bool = false) -> ContextSnapshot {
            ContextSnapshot(["songID": id, "isLoading": loading, "isPlaying": !loading,
                             "currentTime": 10.0, "duration": 240.0,
                             "currentTimeAnchor": Date().timeIntervalSince1970 - 5])
        }
        func song(_ id: String) -> WatchLibrarySong { WatchLibrarySong(id: id, title: id, artist: "") }
        setActive(false)
        applyContext(snapshot("cold"), cover: .unchanged)
        receivePhoneQueue([song("cold")], total: 1, truncated: false)
        precondition(!showsPlaybackInterface && tickerTaskInterval == nil && songID.isEmpty && queue.isEmpty)
        precondition(lastComplicationKey?.songID == "cold")
        setActive(false, dimmed: true)
        precondition(!showsPlaybackInterface && tickerTaskInterval == nil)
        precondition(WatchWidgetAvailability.reports == initialReports)
        setActive(true)
        precondition(showsPlaybackInterface && songID == "cold" && currentTime >= 15)
        precondition(tickerTaskInterval == 100_000_000 && queue == [song("cold")])
        applyContext(snapshot("active", loading: true), cover: .unchanged)
        precondition(isLoading && tickerTaskInterval == nil)
        setActive(false, dimmed: true)
        applyContext(snapshot("dimmed"), cover: .unchanged)
        receivePhoneQueue([song("dimmed")], total: 1, truncated: false)
        precondition(songID == "dimmed" && !isLoading && tickerTaskInterval == 1_000_000_000)
        precondition(queue == [song("dimmed")])
        setActive(false)
        precondition(tickerTaskInterval == nil)
        let before = Self.writes.count
        var invalidations = 0
        withObservationTracking {
            _ = (showsPlaybackInterface, songID, title, isLoading, coverImage, currentTime, queue, showsDisconnected)
        } onChange: {
            MainActor.assumeIsolated { invalidations += 1 }
        }
        let image = UIImage()
        setReachable(false)
        applyContext(snapshot("loading", loading: true), cover: .unchanged)
        receivePhoneQueue([song("loading")], total: 1, truncated: false)
        setActive(false, dimmed: true)
        applyContext(snapshot("latest"), cover: .jpeg(Data([1]), decoded: image))
        applyContext(snapshot("latest"), cover: .unchanged)
        receivePhoneQueue([song("latest")], total: 12, truncated: true)
        print("Background pushes invalidated the playback UI: \(invalidations)")
        precondition(invalidations == 0 && songID == "dimmed" && tickerTaskInterval == nil)
        precondition(WatchWidgetAvailability.reports == initialReports + 1)
        precondition(lastComplicationKey?.songID == "latest" && Self.writes.count == before + 2)
        guard case .jpeg(let data, _) = Self.writes[before + 1], data == Data([1]) else {
            preconditionFailure("Missing background complication cover")
        }
        setActive(true)
        precondition(invalidations == 1 && songID == "latest" && !isLoading && coverImage === image)
        precondition(queue == [song("latest")] && queueTotalCount == 12 && queueTruncated)
        precondition(currentTime >= 15 && tickerTaskInterval == 100_000_000 && Self.writes.count == before + 2)

        // A queue-only wake must not replay an older phone snapshot over a local pause.
        isPlaying = false
        setActive(false)
        receivePhoneQueue([], total: 0, truncated: false)
        setActive(true)
        precondition(queue.isEmpty && !isPlaying && tickerTaskInterval == nil)

        setActive(false)
        applyContext(snapshot("other"), cover: .unchanged)
        applyContext(snapshot("latest"), cover: .unchanged)
        setActive(true)
        precondition(songID == "latest" && coverImage == nil)

        offlinePlayer.current = WatchOfflineFile()
        offlinePlayer.isPlaying = true
        setActive(false)
        applyContext(snapshot("offline"), cover: .clear, isOffline: true)
        applyContext(snapshot("phone"), cover: .unchanged)
        receivePhoneQueue([song("phone")], total: 1, truncated: false)
        setActive(true)
        precondition(songID == "offline" && queue.isEmpty && lastComplicationKey?.songID == "offline")
        precondition(tickerTaskInterval == 100_000_000)
        returnToPhone()
        precondition(songID == "phone" && queue == [song("phone")] && coverImage == nil)
        precondition(lastComplicationKey?.songID == "phone")
        setActive(false)
    }
}

final class HoldProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var counts = (requests: 0, returned: 0)

    func record(request: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if request { counts.requests += 1 } else { counts.returned += 1 }
    }

    var requests: Int { lock.lock(); defer { lock.unlock() }; return counts.requests }
    var returned: Int { lock.lock(); defer { lock.unlock() }; return counts.returned }
}

/// A transfer handed over after the refresh task ended keeps one finish-work assertion until every
/// state still in flight is written. Realtime messages take none, and an expiring activity lets go.
@MainActor
func checkHeldDelivery() async {
    func settle(_ done: () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    }
    let probe = HoldProbe()
    let delivery = WatchStateDelivery(hold: { body in
        probe.record(request: true)
        DispatchQueue.global().async { body(false); probe.record(request: false) }
    })
    delivery.begin(holdingProcess: true)
    delivery.begin()
    delivery.begin(holdingProcess: true)
    try? await Task.sleep(for: .milliseconds(50))
    precondition(probe.requests == 1 && probe.returned == 0 && !delivery.isIdle)
    delivery.finish()
    delivery.finish()
    try? await Task.sleep(for: .milliseconds(50))
    precondition(probe.returned == 0, "The assertion must outlive every write still in flight")
    delivery.finish()
    await settle { probe.returned == 1 }
    precondition(delivery.isIdle && probe.requests == 1 && probe.returned == 1)
    delivery.begin()
    delivery.finish()
    precondition(probe.requests == 1, "Realtime messages must not take an assertion")
    let expiring = WatchStateDelivery(hold: { body in
        probe.record(request: true)
        DispatchQueue.global().async { body(false); probe.record(request: false) }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { body(true) }
    })
    expiring.begin(holdingProcess: true)
    await settle { probe.returned == 2 }
    precondition(probe.requests == 2 && probe.returned == 2 && !expiring.isIdle)
    expiring.finish()
    precondition(expiring.isIdle)

    // Even without an expiration callback, a stalled write must release its assertion.
    delivery.begin(holdingProcess: true)
    await settle { probe.returned == 3 }
    precondition(probe.returned == 3 && !delivery.isIdle)
    delivery.finish()
    precondition(delivery.isIdle)
}

@main struct WatchConnectionSmoke {
    @MainActor
    static func main() async {
        var refresh = WatchSessionRefresh()
        precondition(refresh.beginActivation())
        precondition(!refresh.beginActivation())
        precondition(!refresh.canFinish(activated: false, pending: false))
        refresh.activationCompleted()
        precondition(refresh.canFinish(activated: false, pending: false))
        precondition(refresh.beginActivation())
        refresh.activationCompleted()
        precondition(!refresh.canFinish(activated: true, pending: true))
        precondition(refresh.canFinish(activated: true, pending: false))

        let start = Date(timeIntervalSince1970: 100)
        var state = WatchConnectionPresentation()
        state.setActive(false, reachable: true, now: start)
        state.offlineFilesChanged()
        precondition(!state.hasEnteredForeground)
        precondition(!state.takeOfflineRefresh(playingOffline: false))
        precondition(!state.showsDisconnected(at: start))
        state.setActive(true, reachable: false, now: start)
        precondition(state.hasEnteredForeground)
        precondition(state.takeOfflineRefresh(playingOffline: false))
        precondition(!state.takeOfflineRefresh(playingOffline: false))
        precondition(!state.showsDisconnected(at: start.addingTimeInterval(2.9)))
        precondition(state.showsDisconnected(at: start.addingTimeInterval(3)))
        state.update(reachable: true, now: start.addingTimeInterval(3.1))
        precondition(!state.showsDisconnected(at: start.addingTimeInterval(4)))
        state.setActive(false, reachable: false, now: start.addingTimeInterval(5))
        precondition(state.hasEnteredForeground)
        state.offlineFilesChanged()
        precondition(!state.takeOfflineRefresh(playingOffline: false))
        precondition(state.takeOfflineRefresh(playingOffline: true))
        precondition(!state.showsDisconnected(at: start.addingTimeInterval(100)))
        state.setActive(true, reachable: false, now: start.addingTimeInterval(100))
        precondition(!state.takeOfflineRefresh(playingOffline: false))
        precondition(!state.showsDisconnected(at: start.addingTimeInterval(100)))
        state.update(reachable: true, now: start.addingTimeInterval(101))
        precondition(!state.showsDisconnected(at: start.addingTimeInterval(104)))
        state.update(reachable: false, now: start.addingTimeInterval(105))
        state.update(reachable: false, now: start.addingTimeInterval(107))
        precondition(state.showsDisconnected(at: start.addingTimeInterval(108)))
        state.setActive(false, reachable: false, now: start.addingTimeInterval(110))
        state.setActive(true, reachable: false, now: start.addingTimeInterval(200))
        precondition(!state.showsDisconnected(at: start.addingTimeInterval(201)))
        precondition(state.showsDisconnected(at: start.addingTimeInterval(203)))
        WatchPlayerStore().checkPresentation()
        await WatchPlayerStore().checkPriorityDelivery()
        await WatchPlayerStore().checkDelayedPause()
        await checkHeldDelivery()
        print("Watch connection: cold start, active, dimmed, background, recovery, sustained disconnect, held delivery passed")
    }
}
