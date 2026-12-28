#if os(iOS)
import AVFoundation
import CoreHaptics
import Darwin
import Dispatch
import Foundation
import PrimuseKit

/// Serial-queue-isolated Core Haptics hardware driver managing Layer A (controlled harmonic swell)
/// and Layer B (phase-locked rhythmic transients with `30–80 ms` decaying micro-body envelopes).
final class CoreHapticsOutputDriver: @unchecked Sendable {
    private struct ScheduledTransient {
        let player: CHHapticPatternPlayer
        let expiresAtHostSeconds: TimeInterval
    }

    private let queue = DispatchQueue(label: "com.primuse.music-haptics.driver", qos: .userInteractive)
    private var engine: CHHapticEngine?
    private var continuousPlayer: CHHapticAdvancedPatternPlayer?
    private var isEngineRunning = false
    private var isContinuousActive = false
    private var lastSentIntensity: Float = -1
    private var lastSentSharpness: Float = -1
    private var consecutiveSilentFrames = 0
    private var pendingTransients: [ScheduledTransient] = []
    private var activeGeneration: UInt64?
    private var recentFeel = MusicHapticsRecentFeel()
    private var previewToken: UInt64 = 0

    func start(generation: UInt64) {
        queue.async { [weak self] in
            self?.activeGeneration = generation
            self?.startOnQueue()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.activeGeneration = nil
            self?.stopOnQueue()
        }
    }

    func stop(generation: UInt64) {
        queue.async { [weak self] in
            guard let self, self.activeGeneration == generation else { return }
            self.activeGeneration = nil
            self.stopOnQueue()
        }
    }

    func silenceImmediate() {
        queue.async { [weak self] in
            self?.silenceOnQueue()
        }
    }

    func apply(frame: MusicHapticsFrame, targetHostSeconds: TimeInterval, generation: UInt64) {
        queue.async { [weak self] in
            guard let self, self.activeGeneration == generation else { return }
            self.applyOnQueue(frame: frame, targetHostSeconds: targetHostSeconds)
        }
    }

    func playPreviewPulse(
        style: MusicHapticsStyle,
        intensity: Float,
        customProfile: MusicHapticsCustomProfile = .default
    ) {
        queue.async { [weak self] in
            self?.playPreviewOnQueue(style: style, intensity: intensity, customProfile: customProfile)
        }
    }

    // MARK: - Queue-Isolated Implementation

    private func ensureEngineOnQueue() -> CHHapticEngine? {
        if let engine { return engine }
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return nil }
        do {
            let created = try CHHapticEngine(audioSession: AVAudioSession.sharedInstance())
            created.playsHapticsOnly = true
            created.isAutoShutdownEnabled = false
            let engineID = ObjectIdentifier(created)
            created.stoppedHandler = { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, self.engine.map(ObjectIdentifier.init) == engineID else { return }
                    self.isEngineRunning = false
                    self.isContinuousActive = false
                }
            }
            created.resetHandler = { [weak self] in
                self?.queue.async { [weak self] in
                    guard let self, self.engine.map(ObjectIdentifier.init) == engineID else { return }
                    self.continuousPlayer = nil
                    self.isContinuousActive = false
                    self.lastSentIntensity = -1
                    self.lastSentSharpness = -1
                    self.pendingTransients.removeAll()
                    do {
                        try self.engine?.start()
                        self.isEngineRunning = true
                        self.rebuildContinuousPlayerOnQueue()
                    } catch {
                        self.isEngineRunning = false
                    }
                }
            }
            self.engine = created
            return created
        } catch {
            plog("⚠️ MusicHaptics: CHHapticEngine init failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func startOnQueue() {
        guard let engine = ensureEngineOnQueue() else { return }
        if !isEngineRunning {
            do {
                try engine.start()
                isEngineRunning = true
            } catch {
                plog("⚠️ MusicHaptics: CHHapticEngine start failed: \(error.localizedDescription)")
                return
            }
        }
        rebuildContinuousPlayerOnQueue()
    }

    private func rebuildContinuousPlayerOnQueue() {
        guard let engine, isEngineRunning else { return }
        let baseEvent = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.0),
            ],
            relativeTime: 0,
            duration: 30.0
        )
        do {
            let pattern = try CHHapticPattern(events: [baseEvent], parameters: [])
            let player = try engine.makeAdvancedPlayer(with: pattern)
            player.loopEnabled = true
            player.loopEnd = 30.0
            continuousPlayer = player
            isContinuousActive = false
            lastSentIntensity = -1
            lastSentSharpness = -1
            consecutiveSilentFrames = 0
        } catch {
            plog("⚠️ MusicHaptics: continuous player creation failed: \(error.localizedDescription)")
        }
    }

    private func scheduleTime(
        forTargetHostSeconds targetHostSeconds: TimeInterval,
        nowHostSeconds: TimeInterval,
        engine: CHHapticEngine
    ) -> TimeInterval {
        let delta = targetHostSeconds - nowHostSeconds
        if delta > 0.003 && delta < 0.65 {
            return engine.currentTime + delta
        }
        return CHHapticTimeImmediate
    }

    private func applyOnQueue(frame: MusicHapticsFrame, targetHostSeconds: TimeInterval) {
        guard let engine = ensureEngineOnQueue() else { return }
        if !isEngineRunning {
            do {
                try engine.start()
                isEngineRunning = true
                rebuildContinuousPlayerOnQueue()
            } catch {
                return
            }
        }

        recentFeel.note(frame, at: targetHostSeconds)
        let nowHostSeconds = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let continuousAtTime = scheduleTime(
            forTargetHostSeconds: targetHostSeconds,
            nowHostSeconds: nowHostSeconds,
            engine: engine
        )

        // Layer A: Controlled Harmonic Swell (rests cleanly at 0 during beat gaps).
        if frame.isSilent || frame.continuousIntensity < MusicHapticsRecentFeel.faintestTexture {
            consecutiveSilentFrames += 1
            if isContinuousActive {
                if lastSentIntensity > 0 {
                    sendContinuousParameters(
                        intensity: 0,
                        sharpness: frame.continuousSharpness,
                        atTime: continuousAtTime
                    )
                }
                if consecutiveSilentFrames >= 8 {
                    try? continuousPlayer?.pause(atTime: continuousAtTime)
                    isContinuousActive = false
                }
            }
        } else {
            consecutiveSilentFrames = 0
            if continuousPlayer == nil {
                rebuildContinuousPlayerOnQueue()
            }
            if !isContinuousActive, let player = continuousPlayer {
                do {
                    try player.start(atTime: continuousAtTime)
                    isContinuousActive = true
                    lastSentIntensity = -1
                    lastSentSharpness = -1
                } catch {
                    rebuildContinuousPlayerOnQueue()
                }
            }
            let intensityDelta = abs(frame.continuousIntensity - lastSentIntensity)
            let sharpnessDelta = abs(frame.continuousSharpness - lastSentSharpness)
            if intensityDelta >= 0.012 || sharpnessDelta >= 0.025 || lastSentIntensity < 0 {
                sendContinuousParameters(
                    intensity: frame.continuousIntensity,
                    sharpness: frame.continuousSharpness,
                    atTime: continuousAtTime
                )
            }
        }

        // Prune completed future-scheduled transient players.
        if !pendingTransients.isEmpty {
            pendingTransients.removeAll { $0.expiresAtHostSeconds <= nowHostSeconds }
        }

        // Layer B: Phase-locked rhythmic transients + short decaying micro-body envelopes.
        for transient in frame.transients {
            let hitHostSeconds = targetHostSeconds + transient.offsetSeconds
            let hitAtTime = scheduleTime(
                forTargetHostSeconds: hitHostSeconds,
                nowHostSeconds: nowHostSeconds,
                engine: engine
            )
            fireTransientOnQueue(
                transient,
                atTime: hitAtTime,
                targetHostSeconds: max(nowHostSeconds, hitHostSeconds),
                engine: engine
            )
        }
    }

    private func sendContinuousParameters(intensity: Float, sharpness: Float, atTime: TimeInterval) {
        guard let player = continuousPlayer else { return }
        let clampedIntensity = min(1, max(0, intensity))
        let clampedSharpness = min(1, max(0, sharpness))
        let params = [
            CHHapticDynamicParameter(
                parameterID: .hapticIntensityControl,
                value: clampedIntensity,
                relativeTime: 0
            ),
            CHHapticDynamicParameter(
                parameterID: .hapticSharpnessControl,
                value: clampedSharpness,
                relativeTime: 0
            ),
        ]
        do {
            try player.sendParameters(params, atTime: atTime)
            lastSentIntensity = clampedIntensity
            lastSentSharpness = clampedSharpness
        } catch {
            isContinuousActive = false
        }
    }

    private func fireTransientOnQueue(
        _ transient: MusicHapticsTransient,
        atTime: TimeInterval,
        targetHostSeconds: TimeInterval,
        engine: CHHapticEngine
    ) {
        var events: [CHHapticEvent] = [
            CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: transient.intensity),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: transient.sharpness),
                ],
                relativeTime: 0
            ),
        ]
        if transient.bodyDuration >= 0.018 && transient.bodyIntensity >= 0.04 {
            events.append(
                CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: transient.bodyIntensity),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: transient.bodySharpness),
                        CHHapticEventParameter(parameterID: .sustained, value: 0.0),
                        CHHapticEventParameter(parameterID: .attackTime, value: 0.0),
                        CHHapticEventParameter(parameterID: .decayTime, value: 0.55),
                    ],
                    relativeTime: 0,
                    duration: transient.bodyDuration
                )
            )
        }
        do {
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: atTime)
            if atTime != CHHapticTimeImmediate {
                if pendingTransients.count >= 24 {
                    pendingTransients.removeFirst()
                }
                pendingTransients.append(
                    ScheduledTransient(
                        player: player,
                        expiresAtHostSeconds: targetHostSeconds + transient.bodyDuration + 0.08
                    )
                )
            }
        } catch {
            // Transient failures are non-fatal; continuous recovery happens via resetHandler.
        }
    }

    private func silenceOnQueue() {
        for entry in pendingTransients {
            try? entry.player.stop(atTime: CHHapticTimeImmediate)
        }
        pendingTransients.removeAll()
        if isContinuousActive {
            sendContinuousParameters(intensity: 0, sharpness: 0.15, atTime: CHHapticTimeImmediate)
            try? continuousPlayer?.pause(atTime: CHHapticTimeImmediate)
            isContinuousActive = false
        }
        consecutiveSilentFrames = 0
        lastSentIntensity = 0
    }

    private func stopOnQueue() {
        for entry in pendingTransients {
            try? entry.player.stop(atTime: CHHapticTimeImmediate)
        }
        pendingTransients.removeAll()
        if let player = continuousPlayer {
            try? player.stop(atTime: CHHapticTimeImmediate)
        }
        continuousPlayer = nil
        isContinuousActive = false
        lastSentIntensity = -1
        lastSentSharpness = -1
        consecutiveSilentFrames = 0
        recentFeel = MusicHapticsRecentFeel()
        if isEngineRunning {
            engine?.stop(completionHandler: nil)
            isEngineRunning = false
        }
        engine = nil
    }

    private func playPreviewOnQueue(
        style: MusicHapticsStyle,
        intensity: Float,
        customProfile: MusicHapticsCustomProfile
    ) {
        guard !recentFeel.isFelt(at: AVAudioTime.seconds(forHostTime: mach_absolute_time())) else { return }
        let clamped = min(1, max(0.15, intensity))
        guard let engine = ensureEngineOnQueue() else { return }
        if !isEngineRunning {
            do {
                try engine.start()
                isEngineRunning = true
            } catch {
                return
            }
        }
        previewToken &+= 1
        let token = previewToken
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.activeGeneration == nil, self.previewToken == token else { return }
            self.stopOnQueue()
        }
        let p = style == .custom ? customProfile.makeParameters() : style.parameters
        let boost = MusicHapticsConfiguration.strongIntensityBoost(for: clamped)
        let kickInt = min(1, p.kickGain * clamped * boost)
        let snareInt = min(1, p.snareGain * clamped * boost)
        let punchInt = min(1, p.punchGain * clamped * boost)
        let bodyScale = p.transientBodyScale

        var events: [CHHapticEvent] = [
            // Beat 1: Crisp Kick + short decaying body (followed by clean silence gap)
            CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: kickInt),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.18),
                ],
                relativeTime: 0.0
            ),
            // Beat 2: Crisp Snare snap
            CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: snareInt),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.64),
                ],
                relativeTime: 0.22
            ),
            // Beat 3: Syncopated punch + accent kick
            CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: punchInt * 0.85),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.36),
                ],
                relativeTime: 0.34
            ),
            CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: kickInt),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.16),
                ],
                relativeTime: 0.46
            ),
        ]
        if bodyScale >= 0.45 {
            events.append(
                CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: kickInt * 0.55 * bodyScale),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.14),
                        CHHapticEventParameter(parameterID: .sustained, value: 0.0),
                        CHHapticEventParameter(parameterID: .decayTime, value: 0.55),
                    ],
                    relativeTime: 0.0,
                    duration: 0.055 * Double(bodyScale)
                )
            )
        }
        if p.continuousGain >= 0.32 {
            events.append(
                CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: min(0.45, p.continuousGain * clamped * 0.7)),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: min(1, p.continuousSharpnessBase + 0.12)),
                        CHHapticEventParameter(parameterID: .sustained, value: 0.0),
                        CHHapticEventParameter(parameterID: .attackTime, value: 0.35),
                        CHHapticEventParameter(parameterID: .decayTime, value: 0.60),
                    ],
                    relativeTime: 0.48,
                    duration: 0.18
                )
            )
        }
        do {
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            return
        }
    }
}
#endif
