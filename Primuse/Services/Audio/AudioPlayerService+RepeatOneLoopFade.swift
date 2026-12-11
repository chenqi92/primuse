import Foundation
import PrimuseKit

// 单曲循环每一遍首尾的淡出淡入(#579,规则见 `RepeatOneLoopFadePolicy`)。
//
// 这一遍和下一遍仍按无缝方式排在同一个播放节点上,淡变改的是这个节点的音量:结尾那段压下去、
// 开头那段抬回来,都乘在这首的节目音量(ReplayGain)上。只在要淡的那两段里逐帧跟着播放位置调,
// 其余时候不碰音量;条件不再成立(关了循环、换了输出、关了淡入淡出)时把音量放回节目音量。
// 状态按播放器挂在 `RepeatOneLoopFadeRegistry` 里,不往播放服务的类体里加存储属性。

@MainActor
final class RepeatOneLoopFadeState {
    var rampTimer: Timer?
    /// 最近一次乘上去的倍数;1 表示音量没被这里压过。
    var appliedGain: Float = 1
}

@MainActor
enum RepeatOneLoopFadeRegistry {
    static var states: [ObjectIdentifier: RepeatOneLoopFadeState] = [:]
}

extension AudioEngine {
    /// 按 `gain` 缩放主节点的节目音量,改了返回 true。暂停 / 继续那一下短淡变进行中、高保真直通、
    /// 隔空播放走系统缓冲时不碰。
    @discardableResult
    func applyLoopFadeGain(_ gain: Float) -> Bool {
        guard outputMode == .effects, !usesAirPlaySampleBufferBackend, transportFadeTask == nil,
              let playerNode else { return false }
        let clamped = gain.isFinite ? min(max(gain, 0), 1) : 1
        playerNode.volume = primaryProgramVolume * clamped
        return true
    }
}

extension AudioPlayerService {
    /// 这首此刻要不要在循环首尾淡变,要的话每段多长。
    private var repeatOneLoopFadeSide: TimeInterval? {
        guard repeatMode == .one, playbackSettings.crossfadeEnabled,
              RepeatOneLoopFadePolicy.applies(
                isEffectsOutput: playbackSettings.outputMode == .effects,
                crossfadeEnabled: playbackSettings.crossfadeEnabled,
                repeatsOne: repeatMode == .one,
                isMusic: !currentItemIsSpokenWord && !currentItemIsAmbient && !isMedleyActive && !isLiveRadio,
                usesLocalTransport: !isCastingMode && !isAppleMusicMode && !isSystemMediaPlaybackActive,
                playsWholeSong: currentSong?.appliedPlaybackRange == nil && !holdsQueueAtCurrentTrackEnd
              ) else { return nil }
        return RepeatOneLoopFadePolicy.sideDuration(
            crossfadeDuration: playbackSettings.crossfadeDuration,
            songDuration: duration
        )
    }

    /// 播放时钟每一拍调:快到结尾或刚开头时起一个逐帧的小定时器,其余时候收掉。
    func updateRepeatOneLoopFade() {
        guard let side = repeatOneLoopFadeSide,
              RepeatOneLoopFadePolicy.needsRamp(position: currentTime, songDuration: duration, side: side) else {
            stopRepeatOneLoopFade(restoringVolume: true)
            return
        }
        let key = ObjectIdentifier(self)
        let state = RepeatOneLoopFadeRegistry.states[key] ?? RepeatOneLoopFadeState()
        RepeatOneLoopFadeRegistry.states[key] = state
        guard state.rampTimer == nil else { return }
        // 和播放时钟、交叉淡变的定时器同一种写法:回调里不碰定时器本身,回到主线程再走一步。
        let timer = Timer(timeInterval: Self.repeatOneLoopFadeTick, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepRepeatOneLoopFade()
            }
        }
        state.rampTimer = timer
        // 放进 common 模式:列表正在拖动时也照样走。和交叉淡变的定时器一样,先存好再交给 RunLoop,之后不再碰它。
        RunLoop.main.add(timer, forMode: .common)
        stepRepeatOneLoopFade()
    }

    private func stepRepeatOneLoopFade() {
        guard let state = RepeatOneLoopFadeRegistry.states[ObjectIdentifier(self)] else { return }
        guard let side = repeatOneLoopFadeSide else {
            stopRepeatOneLoopFade(restoringVolume: true)
            return
        }
        // 暂停了:定时器先收掉,音量留在原处,接着放时下一拍从当时的位置接着算。
        guard isPlaying else {
            stopRepeatOneLoopFade(restoringVolume: false)
            return
        }
        // 缓冲、换歌加载中、手动切歌的短转场:这一下不动。
        guard !isLoading, !isCrossfading else { return }
        let position = localPlaybackClockDecision(isTransitioning: false).visibleTime ?? interpolatedTime()
        guard RepeatOneLoopFadePolicy.needsRamp(position: position, songDuration: duration, side: side) else {
            stopRepeatOneLoopFade(restoringVolume: true)
            return
        }
        let gain = RepeatOneLoopFadePolicy.gain(position: position, songDuration: duration, side: side)
        // 节目音量可能刚被别处重设过(换歌、ReplayGain),压着的时候每一步都重写一次。
        guard gain < 1 || state.appliedGain < 1 else { return }
        if audioEngine.applyLoopFadeGain(gain) {
            state.appliedGain = gain
        }
    }

    /// 收掉逐帧定时器;压过音量的话放回节目音量。
    func stopRepeatOneLoopFade(restoringVolume: Bool) {
        guard let state = RepeatOneLoopFadeRegistry.states[ObjectIdentifier(self)] else { return }
        state.rampTimer?.invalidate()
        state.rampTimer = nil
        guard restoringVolume, state.appliedGain < 1 else { return }
        if audioEngine.applyLoopFadeGain(1) {
            state.appliedGain = 1
        }
    }

    /// 逐帧调音量的间隔:一段淡变最短 0.3 秒,25 毫秒一步听不出台阶。
    static let repeatOneLoopFadeTick: TimeInterval = 0.025
}
