#if os(tvOS)
import AVFoundation
import Foundation
import Network
import PrimuseKit

extension Notification.Name {
    static let primuseTVNetworkPathDidChange = Notification.Name("primuse.tv.networkPathDidChange")
}

extension TVAudioEngine {
    var isAwaitingInterruptionEnd: Bool {
        shouldResumeAfterInterruption
    }

    func installStalledObserver(
        for item: AVPlayerItem,
        expectedItemID: ObjectIdentifier
    ) {
        guard isLiveStream else { return }
        let center = NotificationCenter.default
        stalledObserver = center.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleLiveStallRecovery(expectedItemID: expectedItemID)
            }
        }
        failedToPlayToEndObserver = center.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] note in
            let message = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            MainActor.assumeIsolated {
                guard let self,
                      self.isLiveStream,
                      self.activeItemID == expectedItemID else { return }
                self.lastLiveFailureShouldReconnect = true
                self.reportFailure(message ?? PMString("ext.tv.playback.failed"))
            }
        }
    }

    func scheduleLiveStallRecovery(expectedItemID: ObjectIdentifier) {
        guard isLiveStream,
              activeItemID == expectedItemID,
              liveStallTask == nil else { return }
        let requestID = liveRequest?.id
        let timeout = RadioStallWatchdogPolicy.stallTimeoutSeconds
        liveStallTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            guard let self,
                  self.isLiveStream,
                  self.liveRequest?.id == requestID,
                  self.activeItemID == expectedItemID,
                  self.player.currentItem.map(ObjectIdentifier.init) == expectedItemID,
                  self.player.timeControlStatus != .playing else { return }
            self.liveStallTask = nil
            self.lastLiveFailureShouldReconnect = true
            plog("📺 TV live radio stall watchdog triggered after \(Int(timeout))s; reconnecting")
            self.reportFailure(PMString("ext.tv.playback.failed"))
        }
    }

    func removeStalledObserver() {
        liveStallTask?.cancel()
        liveStallTask = nil
        waitWatchdogTask?.cancel()
        waitWatchdogTask = nil
        playerTimeControlObs?.invalidate()
        playerTimeControlObs = nil
        playerStatusObs?.invalidate()
        playerStatusObs = nil
        if let stalledObserver {
            NotificationCenter.default.removeObserver(stalledObserver)
            self.stalledObserver = nil
        }
        if let failedToPlayToEndObserver {
            NotificationCenter.default.removeObserver(failedToPlayToEndObserver)
            self.failedToPlayToEndObserver = nil
        }
    }
}

/// Feeds `NetworkPathState` on the TV and wakes live radio reconnect when network becomes reachable.
enum TVNetworkPathRecorder {
    nonisolated(unsafe) private static var monitor: NWPathMonitor?
    private static let lock = NSLock()

    static func start() {
        lock.lock()
        defer { lock.unlock() }
        guard monitor == nil else { return }
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { path in
            let isUnsatisfied = path.status == .unsatisfied
            let isReachable = path.status == .satisfied
            NetworkPathState.record(unsatisfied: isUnsatisfied)
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .primuseTVNetworkPathDidChange,
                    object: nil,
                    userInfo: ["isReachable": isReachable]
                )
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.welape.primuse.tv.network-path"))
        monitor = pathMonitor
    }
}
#endif
