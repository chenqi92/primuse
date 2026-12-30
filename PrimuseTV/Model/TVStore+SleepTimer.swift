import Foundation
import PrimuseKit

extension TVStore {
    /// 睡眠定时:关→15→30→60→关 分钟。到点淡出后停止播放。
    func cycleSleepTimer() {
        let presets = [0, 15, 30, 60]
        let cur = presets.firstIndex(of: sleepTimerMinutes) ?? 0
        setSleepTimer(minutes: presets[(cur + 1) % presets.count])
    }

    /// 按分钟定时;0 关闭。与「本集结束 / 整本听完 / 本章结束」互斥；最后 30 秒复用 `SleepFadePolicy` 平滑淡出。
    func setSleepTimer(minutes: Int) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        engine.setMixVolume(1)

        let clampedMinutes = min(max(0, minutes), Int(SleepTimerSchedulePolicy.maximumDuration / 60))
        guard clampedMinutes > 0 else {
            applySleepTimerState(minutes: 0, endDate: nil, stopAfterItemID: nil)
            return
        }
        let endDate = Date().addingTimeInterval(Double(clampedMinutes) * 60)
        applySleepTimerState(minutes: clampedMinutes, endDate: endDate, stopAfterItemID: nil)

        // 到点停止都走 pausePlayback 而不是 engine.pause():电台要先断掉重连任务和
        // 解析任务,并在 .loading 阶段用 stop(),否则到点后又被拉起来接着播。
        sleepTimerTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.sleepTimerEndDate == endDate else { return }
            let fadeStart = max(0, endDate.timeIntervalSinceNow - SleepFadePolicy.fadeDuration)
            do {
                try await Task.sleep(for: .seconds(fadeStart))
            } catch {
                return
            }
            guard !Task.isCancelled, self.sleepTimerEndDate == endDate else { return }

            let finishesTrackEnabled = UserDefaults.standard.bool(
                forKey: SleepTimerSchedulePolicy.finishesTrackPreferenceKey
            )
            let shouldWaitForTrackEnd = { (delay: TimeInterval) -> Bool in
                guard self.hasNowPlaying, self.isPlaying else { return false }
                return SleepTimerSchedulePolicy.shouldFinishTrack(
                    isEnabled: finishesTrackEnabled,
                    isMusic: !self.currentItemIsSpokenWord,
                    isLiveRadio: self.isLiveRadio,
                    trackDuration: self.duration,
                    position: self.engine.currentTime + max(0, delay)
                )
            }

            if shouldWaitForTrackEnd(endDate.timeIntervalSinceNow) {
                do {
                    try await Task.sleep(for: .seconds(max(0, endDate.timeIntervalSinceNow)))
                } catch {
                    return
                }
                guard !Task.isCancelled, self.sleepTimerEndDate == endDate else { return }
                if shouldWaitForTrackEnd(0) {
                    plog("🎧 TV sleep: timer ran out, letting '\(self.nowPlaying.title)' finish")
                    self.sleepTimerTask = nil
                    self.applySleepTimerState(minutes: 0, endDate: nil, stopAfterItemID: self.nowPlaying.songID)
                    return
                }
                self.sleepTimerTask = nil
                self.applySleepTimerState(minutes: 0, endDate: nil, stopAfterItemID: nil)
                if self.currentItemIsSpokenWord {
                    self.sleepTimerPausedSongID = self.currentSongID ?? self.currentPodcastEpisodeID
                }
                self.pausePlayback()
                return
            }

            while true {
                guard !Task.isCancelled, self.sleepTimerEndDate == endDate else { return }
                let remaining = endDate.timeIntervalSinceNow
                if remaining <= 0 { break }
                self.engine.setMixVolume(SleepFadePolicy.volume(remaining: remaining))
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, self.sleepTimerEndDate == endDate else { return }
            self.sleepTimerTask = nil
            self.applySleepTimerState(minutes: 0, endDate: nil, stopAfterItemID: nil)
            if self.currentItemIsSpokenWord {
                self.sleepTimerPausedSongID = self.currentSongID ?? self.currentPodcastEpisodeID
            }
            self.pausePlayback()
            self.engine.setMixVolume(1)
        }
    }

    func cancelSleepTimer() {
        setSleepTimer(minutes: 0)
    }
}
