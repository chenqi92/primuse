#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    func scheduleRadioReconnect(immediate: Bool = false) {
        guard isLiveRadio,
              let station = currentRadioStation,
              let requestID = activePlaybackRequestID else { return }
        if immediate {
            radioReconnectTask?.cancel()
            radioReconnectTask = nil
            radioReconnectAttempt = 0
        } else {
            guard radioReconnectTask == nil else { return }
            radioReconnectAttempt += 1
        }
        startRadioNetworkRecoveryObserverIfNeeded()
        let attempt = radioReconnectAttempt
        guard immediate || attempt <= 6 else { return }
        let delay = RadioReconnectPolicy.backoffDelaySeconds(attempt: attempt, immediate: immediate)
        radioReconnectTask = Task { @MainActor [weak self] in
            if delay > 0 {
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled,
                  let self,
                  self.isLiveRadio,
                  self.currentRadioStationID == station.id else { return }
            do {
                let url = try await self.coordinator.resolveRadioStream(
                    for: station,
                    requestID: requestID,
                    forceRefresh: station.requiresSourceStreamResolution
                )
                guard self.isCurrentPlaybackRequest(
                    requestID,
                    isCancelled: Task.isCancelled
                ), self.currentRadioStationID == station.id else { return }
                self.radioReconnectTask = nil
                self.playbackIssue = nil
                self.engine.loadLiveRadio(
                    url: url.url,
                    headers: url.headers,
                    title: self.currentRadioStation?.name ?? station.name,
                    subtitle: self.radioMetadataTitle.isEmpty
                        ? station.tvPlaybackSubtitle
                        : self.radioMetadataTitle,
                    format: station.streamFormat.displayName,
                    streamFormat: station.streamFormat,
                    isSourceBacked: station.requiresSourceStreamResolution
                )
            } catch {
                guard self.isCurrentPlaybackRequest(
                    requestID,
                    isCancelled: Task.isCancelled
                ), self.currentRadioStationID == station.id else { return }
                self.radioReconnectTask = nil
                guard !(error is CancellationError) else { return }
                self.playbackIssue = self.coordinator.radioPlaybackIssue(
                    for: error,
                    station: station
                )
                self.scheduleRadioReconnect()
            }
        }
    }

    @discardableResult
    func handleRadioNetworkRecoveryIfNeeded(
        isNetworkReachable: Bool = !NetworkPathState.isUnavailable
    ) -> Bool {
        guard currentRadioStation != nil,
              activePlaybackRequestID != nil,
              RadioStallWatchdogPolicy.shouldTriggerImmediateReconnectOnNetworkReachability(
                  isLiveRadio: isLiveRadio,
                  isNetworkReachable: isNetworkReachable,
                  playbackIntended: activePlaybackRequestID != nil,
                  awaitingInterruptionEnd: engine.isAwaitingInterruptionEnd,
                  hasPendingReconnect: radioReconnectTask != nil,
                  isPlaying: engine.isPlaying
              ) else {
            return false
        }
        plog("📺 TV network path recovered; reconnecting live radio immediately")
        scheduleRadioReconnect(immediate: true)
        return true
    }

    func startRadioNetworkRecoveryObserverIfNeeded() {
        guard radioNetworkRecoveryObserver == nil else { return }
        radioNetworkRecoveryObserver = NotificationCenter.default.addObserver(
            forName: .primuseTVNetworkPathDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let reachable = note.userInfo?["isReachable"] as? Bool ?? !NetworkPathState.isUnavailable
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.isLiveRadio || self.activePlaybackRequestID == nil {
                    self.stopRadioNetworkRecoveryObserver()
                    return
                }
                _ = self.handleRadioNetworkRecoveryIfNeeded(isNetworkReachable: reachable)
            }
        }
    }

    func cancelRadioReconnect(resetAttempt: Bool = false) {
        radioReconnectTask?.cancel()
        radioReconnectTask = nil
        if resetAttempt {
            radioReconnectAttempt = 0
        }
        stopRadioNetworkRecoveryObserver()
    }

    func stopRadioNetworkRecoveryObserver() {
        guard let observer = radioNetworkRecoveryObserver else { return }
        NotificationCenter.default.removeObserver(observer)
        radioNetworkRecoveryObserver = nil
    }
}
#endif
