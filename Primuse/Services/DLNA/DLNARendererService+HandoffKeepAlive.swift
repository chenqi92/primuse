import Foundation
import PrimuseKit

extension DLNARendererService {
    /// 本机播完归零以便重播。控制点两次轮询可能跨过曲尾，仍需看到同一首歌的最终位置。
    var didFinishReceivingTrack: Bool {
        guard player.isAtTrackEnd, transportState == "STOPPED",
              player.askedStopCommand != player.castingCommandGeneration,
              let song = player.currentSong, song.sourceID == AudioPlayerService.dlnaSourceID,
              let item = currentTransportItem else { return false }
        return song.filePath == item.uri
    }

    func reportedPosition(duration: TimeInterval) -> TimeInterval {
        guard didFinishReceivingTrack, duration > 0 else { return player.currentTime }
        return duration
    }

    /// 根据 (DLNA running, keepAlive 开关, 曲间交接宽限期, 真歌是否在播, 是否正向外投送) 调度静音保活。
    func syncKeepAliveState() {
        let receiverKeepAlive = DLNARendererTransportPolicy.shouldMaintainReceiverKeepAlive(
            isRunning: isRunning,
            keepAliveInBackground: keepAliveInBackground,
            isInTrackEndHandoffGrace: isInTrackEndHandoffGrace,
            isPlaying: player.isPlaying,
            isCastingOutward: player.isCastingMode
        )
        if receiverKeepAlive || player.shouldMaintainCastingKeepAlive {
            player.audioEngine.startSilenceKeepAlive()
        } else {
            player.audioEngine.stopSilenceKeepAlive()
        }
    }

    /// 接收端单曲自然播完等待远端控制点推下一首时，保持短暂静音音频会话宽限期，防止未开常驻后台保活时熄屏瞬间被系统挂起。
    func beginTrackEndHandoffGraceIfNeeded() {
        guard isRunning,
              activeControllerID != nil,
              player.currentSong?.sourceID == AudioPlayerService.dlnaSourceID else {
            return
        }
        trackEndHandoffGraceTask?.cancel()
        isInTrackEndHandoffGrace = true
        let duration = DLNARendererTransportPolicy.effectiveDuration(
            playerDuration: player.duration, itemDuration: currentTransportItem?.duration
        )
        logEvent(.event, "AVTransport end state=\(transportState) position=\(formatTime(reportedPosition(duration: duration)))/\(formatTime(duration))")
        syncKeepAliveState()
        let seconds = DLNARendererTransportPolicy.handoffKeepAliveGraceSeconds
        trackEndHandoffGraceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Int((seconds * 1_000).rounded())))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.isInTrackEndHandoffGrace = false
            self.trackEndHandoffGraceTask = nil
            self.syncKeepAliveState()
            if !self.keepAliveInBackground,
               !self.player.isPlaying,
               !self.player.isLoading,
               !self.player.shouldMaintainCastingKeepAlive {
                AudioSessionManager.shared.deactivate()
            }
        }
    }

    func cancelTrackEndHandoffGrace(deactivateSessionIfIdle: Bool) {
        trackEndHandoffGraceTask?.cancel()
        trackEndHandoffGraceTask = nil
        let wasHolding = isInTrackEndHandoffGrace
        isInTrackEndHandoffGrace = false
        syncKeepAliveState()
        if deactivateSessionIfIdle,
           wasHolding,
           !keepAliveInBackground,
           !player.isPlaying,
           !player.isLoading,
           !player.shouldMaintainCastingKeepAlive {
            AudioSessionManager.shared.deactivate()
        }
    }

    func controllerName(from userAgent: String?, address: String) -> String {
        guard let userAgent else { return address }
        let cleaned = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return address }

        let lower = cleaned.lowercased()
        let knownClients: [(needle: String, name: String)] = [
            ("kazoo", "Linn Kazoo"),
            ("lumin", "LUMIN"),
            ("mconnect", "mconnect"),
            ("symfonium", "Symfonium"),
            ("audirvana", "Audirvāna"),
            ("roon", "Roon"),
            ("jriver", "JRiver"),
            ("vlc", "VLC"),
            ("plex", "Plex"),
            ("hi-fi cast", "Hi-Fi Cast"),
            ("hificast", "Hi-Fi Cast"),
            ("bubbleupnp", "BubbleUPnP"),
            ("audio station", "Audio Station"),
            ("audiostation", "Audio Station"),
            ("synology", "Synology Audio Station"),
            ("foobar", "foobar2000"),
            ("kodi", "Kodi"),
            ("windows", "Windows DLNA")
        ]
        if let matched = knownClients.first(where: { lower.contains($0.needle) }) {
            return matched.name
        }

        let token = cleaned
            .split { char in char == " " || char == "(" || char == ";" }
            .first
            .map(String.init)?
            .split(separator: "/")
            .first
            .map(String.init)?
            .trimmingCharacters(in: .punctuationCharacters)
        if let token, token.count > 1, token.lowercased() != "upnp" {
            return token
        }
        return address
    }

    func controllerDetail(from userAgent: String?, name: String) -> String? {
        guard let userAgent else { return nil }
        let cleaned = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != name else { return nil }
        if cleaned.count > 64 {
            return String(cleaned.prefix(61)) + "..."
        }
        return cleaned
    }
}
