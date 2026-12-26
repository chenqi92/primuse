#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    var liveRadioTrack: String? {
        guard isLiveRadio, currentRadioStationID != nil, !radioMetadataTitle.isEmpty else { return nil }
        return radioMetadataTitle
    }

    func radioSubtitle(for station: RadioStation) -> String {
        if station.id == currentRadioStationID, let liveRadioTrack { return liveRadioTrack }
        return station.tvPlaybackSubtitle
    }

    var miniPlayerSubtitle: String {
        isLiveRadio ? (liveRadioTrack ?? PMString("ext.tv.radio.live")) : nowPlayingItemText.subtitle
    }

    @discardableResult
    func scheduleRadioReconnect(immediate: Bool = false) -> Bool {
        guard isLiveRadio, radioReconnectAttempt < 6,
              let station = currentRadioStation,
              let requestID = activePlaybackRequestID else { return false }
        if let pending = radioReconnectTask {
            guard immediate else { return false }
            pending.cancel()
        }
        startRadioNetworkRecoveryObserverIfNeeded()
        let attempt = radioReconnectAttempt + 1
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
                  self.isLiveRadio, self.activePlaybackRequestID == requestID,
                  self.currentRadioStationID == station.id else { return }
            self.radioReconnectAttempt = attempt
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
                    subtitle: self.radioSubtitle(for: station),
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
                if !TVRemoteFailureText.isUserAuthenticationRefusal(error) {
                    self.scheduleRadioReconnect()
                }
            }
        }
        return true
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
                  awaitingInterruptionEnd: engine.shouldResumeAfterInterruption,
                  hasPendingReconnect: radioReconnectTask != nil,
                  isPlaying: engine.isPlaying
              ) else {
            return false
        }
        return scheduleRadioReconnect(immediate: true)
    }

    func startRadioNetworkRecoveryObserverIfNeeded() {
        guard radioNetworkRecoveryObserver == nil else { return }
        radioNetworkRecoveryObserver = NotificationCenter.default.addObserver(
            forName: .primuseTVRadioNetworkRecovered,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.isLiveRadio || self.activePlaybackRequestID == nil {
                    self.stopRadioNetworkRecoveryObserver()
                    return
                }
                self.handleRadioNetworkRecoveryIfNeeded()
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
