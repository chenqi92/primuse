import Foundation
import PrimuseKit

extension AudioPlayerService {
    // MARK: - Crossfade ramp

    func startCrossfadeRamp(
        duration: Double,
        attemptID: UUID,
        playID rampPlayID: UUID,
        nextSong: Song,
        nextURL: URL,
        nextDecoderKind: DecoderKind,
        programVolume incomingProgramVolume: Float,
        adaptiveCurves: TransitionCurvePair? = nil
    ) {
        guard crossfadeAttemptID == attemptID,
              playID == rampPlayID,
              committedCrossfade?.attemptID == attemptID else { return }
        // primary 此刻还是出去的那首, 它的稳态音量就是淡出的起点。
        let outgoingProgramVolume = audioEngine.primaryProgramVolume
        // The classic ramp counts 50 ms steps. An adaptive one steps every
        // 10 ms when it is shorter than a second and follows the clock instead
        // of counting: a tick that comes late then lands on the level it
        // should have had, and the blend still ends on time.
        let tick = adaptiveCurves == nil
            ? TransitionRampTiming.classicTick
            : TransitionRampTiming.tick(forAdaptiveDuration: duration)
        let totalSteps = max(1, (duration / TransitionRampTiming.classicTick).finiteInt(or: 1))
        let stepCounter = StepCounter()
        let adaptiveClock = AdaptiveRampClock()
        _ = adaptiveClock.advance(now: ProcessInfo.processInfo.systemUptime)
        crossfadeTimerAttemptID = attemptID
        let timer = Timer(timeInterval: tick, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.crossfadeAttemptID == attemptID,
                      self.playID == rampPlayID else {
                    if self?.crossfadeTimerAttemptID == attemptID {
                        self?.crossfadeTimer?.invalidate()
                        self?.crossfadeTimer = nil
                        self?.crossfadeTimerAttemptID = nil
                    }
                    return
                }
                // AudioEngine pauses both physical nodes. Freeze the ramp too;
                // otherwise a user pause completes the swap in silence.
                guard self.isPlaying else { return }
                stepCounter.value += 1
                let progress: Float
                if adaptiveCurves != nil {
                    progress = Float(adaptiveClock.advance(now: ProcessInfo.processInfo.systemUptime) / duration)
                } else {
                    progress = Float(stepCounter.value) / Float(totalSteps)
                }

                if progress >= 1.0 {
                    if self.crossfadeTimerAttemptID == attemptID {
                        self.crossfadeTimer?.invalidate()
                        self.crossfadeTimer = nil
                        self.crossfadeTimerAttemptID = nil
                    }
                    self.completeCrossfade(
                        attemptID: attemptID,
                        playID: rampPlayID,
                        nextSong: nextSong,
                        nextURL: nextURL,
                        nextDecoderKind: nextDecoderKind,
                        programVolume: incomingProgramVolume
                    )
                } else {
                    // Equal-power curve between the two songs' own program
                    // volumes: the outgoing song fades out from its ReplayGain
                    // level and the incoming one fades in to its own, so the
                    // transition never steps through unity gain.
                    let volumes = (adaptiveCurves ?? .equalPower).volumes(
                        progress: Double(progress),
                        outgoingGain: outgoingProgramVolume,
                        incomingGain: incomingProgramVolume
                    )
                    self.audioEngine.setCrossfadeVolumes(
                        primary: volumes.outgoing,
                        crossfade: volumes.incoming
                    )
                    if adaptiveCurves != nil { self.transitionBoundary.rampObserver?(volumes.outgoing, volumes.incoming) }
                }
            }
        }
        crossfadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}

/// Elapsed blend time of an adaptive ramp: real time between the ticks that
/// ran while playback was going, so a pause freezes it and a late tick
/// catches up instead of falling behind.
final class AdaptiveRampClock: @unchecked Sendable {
    private var elapsed: TimeInterval = 0
    private var last: TimeInterval?

    /// Longest stretch one tick may add: a stall must not jump the blend to its end.
    private static let longestStep: TimeInterval = 0.25

    func advance(now: TimeInterval) -> TimeInterval {
        if let last { elapsed += max(0, min(now - last, Self.longestStep)) }
        last = now
        return elapsed
    }
}
