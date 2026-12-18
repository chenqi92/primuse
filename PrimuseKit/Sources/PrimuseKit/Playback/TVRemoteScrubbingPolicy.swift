import CoreGraphics
import Foundation
import os

/// Siri Remote 触控表面连续揉搓（线性阻尼 + 外圈飞轮画圈 + 过阻尼惯性余韵 + 章节/书签磁吸凹槽）策略。
public enum TVRemoteScrubbingPolicy {
    public static let activationThresholdPoints: Double = 8.0
    public static let referenceTrackpadSpanPoints: Double = 300.0
    public static let fineVelocityCeiling: Double = 240.0
    public static let velocityScaleDivisor: Double = 480.0
    public static let maximumVelocityGain: Double = 5.5
    public static let defaultSmoothingFactor: Double = 0.72
    public static let coastActivationVelocity: Double = 280.0
    public static let coastTimeConstant: Double = 0.09
    public static let coastStopThreshold: Double = 0.25

    public static func shouldActivateHorizontalScrub(translationX: Double, translationY: Double) -> Bool {
        let ax = abs(translationX)
        let ay = abs(translationY)
        guard ax.isFinite, ay.isFinite else { return false }
        return ax >= activationThresholdPoints && ax > ay * 1.35
    }

    public static func isPredominantlyHorizontalVelocity(velocityX: Double, velocityY: Double) -> Bool {
        let vx = abs(velocityX)
        let vy = abs(velocityY)
        guard vx.isFinite, vy.isFinite else { return false }
        if vx < 1e-3 && vy < 1e-3 { return false }
        return vx > vy * 1.3
    }

    public static func effectiveActivationDelta(translationX: Double) -> Double {
        guard translationX.isFinite else { return 0 }
        let magnitude = max(0, abs(translationX) - activationThresholdPoints)
        return magnitude == 0 ? 0 : copysign(magnitude, translationX)
    }

    public static func fineSpanSeconds(forDuration duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        if duration <= 30 { return duration }
        let adaptive = sqrt(duration) * 1.45
        return min(duration, min(180.0, max(30.0, adaptive)))
    }

    /// 外圈飞轮旋钮模式（Circular Jog）旋转一整圈（2π）所推进的精细秒数。
    public static func jogSecondsPerRevolution(forDuration duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        if duration <= 24 { return duration }
        let adaptive = sqrt(duration) * 0.9
        return min(duration, min(90.0, max(24.0, adaptive)))
    }

    public static func velocityGain(pointsPerSecond velocity: Double) -> Double {
        let speed = abs(velocity)
        guard speed.isFinite, speed > fineVelocityCeiling else { return 1.0 }
        let normalizedExcess = (speed - fineVelocityCeiling) / velocityScaleDivisor
        let gain = 1.0 + pow(normalizedExcess, 1.12)
        return min(maximumVelocityGain, gain)
    }

    public static func steppedTime(
        from currentScrubTime: Double,
        deltaPoints: Double,
        velocityPointsPerSecond: Double,
        duration: Double,
        trackpadSpanPoints: Double = referenceTrackpadSpanPoints
    ) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        let clampedCurrent = min(max(0, currentScrubTime.isFinite ? currentScrubTime : 0), duration)
        guard deltaPoints.isFinite, abs(deltaPoints) > 0 else { return clampedCurrent }
        let span = max(60.0, trackpadSpanPoints.isFinite ? trackpadSpanPoints : referenceTrackpadSpanPoints)
        let baseSeconds = (deltaPoints / span) * fineSpanSeconds(forDuration: duration)
        let gainedSeconds = baseSeconds * velocityGain(pointsPerSecond: velocityPointsPerSecond)
        return min(max(0, clampedCurrent + gainedSeconds), duration)
    }

    public static func steppedJogTime(
        from currentScrubTime: Double,
        deltaRadians: Double,
        duration: Double
    ) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        let clampedCurrent = min(max(0, currentScrubTime.isFinite ? currentScrubTime : 0), duration)
        guard deltaRadians.isFinite, abs(deltaRadians) > 0 else { return clampedCurrent }
        let secondsPerRad = jogSecondsPerRevolution(forDuration: duration) / (2.0 * .pi)
        return min(max(0, clampedCurrent + deltaRadians * secondsPerRad), duration)
    }

    /// 伪触觉章节/书签磁吸势阱（三次连续曲线 `f(u) = u³`）。
    public static func applyMagneticDetent(
        candidateTime: Double,
        velocityPointsPerSecond: Double,
        duration: Double,
        anchors: [Double]
    ) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        let clamped = min(max(0, candidateTime.isFinite ? candidateTime : 0), duration)
        guard abs(velocityPointsPerSecond) <= fineVelocityCeiling, !anchors.isEmpty else {
            return clamped
        }
        let radius = min(2.5, max(0.35, fineSpanSeconds(forDuration: duration) * 0.018))
        var nearestAnchor: Double?
        var minDistance = Double.greatestFiniteMagnitude
        for anchor in anchors where anchor.isFinite && anchor > radius && anchor < duration - radius {
            let d = abs(clamped - anchor)
            if d < minDistance {
                minDistance = d
                nearestAnchor = anchor
            }
        }
        guard let targetAnchor = nearestAnchor, minDistance <= radius else {
            return clamped
        }
        let u = (clamped - targetAnchor) / radius
        return min(max(0, targetAnchor + radius * (u * u * u)), duration)
    }

    public static func smoothedTime(
        previous: Double,
        target: Double,
        duration: Double,
        smoothingFactor: Double = defaultSmoothingFactor
    ) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        let clampedPrev = min(max(0, previous.isFinite ? previous : 0), duration)
        let clampedTarget = min(max(0, target.isFinite ? target : 0), duration)
        let alpha = min(max(0.1, smoothingFactor.isFinite ? smoothingFactor : defaultSmoothingFactor), 1.0)
        let blended = clampedPrev + (clampedTarget - clampedPrev) * alpha
        if blended < 0.05 && clampedTarget == 0 { return 0 }
        if duration - blended < 0.05 && clampedTarget == duration { return duration }
        return min(max(0, blended), duration)
    }

    public static func initialCoastTimeVelocity(
        releaseVelocityPointsPerSecond vx: Double,
        duration: Double,
        isCircularJog: Bool,
        trackpadSpanPoints: Double = referenceTrackpadSpanPoints
    ) -> Double {
        guard !isCircularJog, duration.isFinite, duration > 0,
              vx.isFinite, abs(vx) >= coastActivationVelocity else {
            return 0
        }
        let span = max(60.0, trackpadSpanPoints.isFinite ? trackpadSpanPoints : referenceTrackpadSpanPoints)
        let fineSpan = fineSpanSeconds(forDuration: duration)
        let rawMediaPerSec = (vx / span) * fineSpan * min(2.4, velocityGain(pointsPerSecond: vx) * 0.55)
        let maxTotalCoastSeconds = fineSpan * 0.22
        let maxInitialVelocity = maxTotalCoastSeconds / coastTimeConstant
        return min(max(-maxInitialVelocity, rawMediaPerSec), maxInitialVelocity)
    }

    public static func stepCoast(
        currentTime: Double,
        timeVelocity: Double,
        dt: Double,
        duration: Double
    ) -> (time: Double, velocity: Double) {
        guard duration.isFinite, duration > 0 else { return (0, 0) }
        let clamped = min(max(0, currentTime.isFinite ? currentTime : 0), duration)
        guard timeVelocity.isFinite, abs(timeVelocity) >= coastStopThreshold,
              dt.isFinite, dt > 0 else {
            return (clamped, 0)
        }
        let clampedDt = min(dt, 0.1)
        let decay = exp(-clampedDt / coastTimeConstant)
        let deltaMedia = timeVelocity * coastTimeConstant * (1.0 - decay)
        let nextTime = min(max(0, clamped + deltaMedia), duration)
        let nextVelocity = (nextTime <= 0 || nextTime >= duration) ? 0 : (timeVelocity * decay)
        return (nextTime, abs(nextVelocity) < coastStopThreshold ? 0 : nextVelocity)
    }
}

/// 三代 Siri Remote 触控圆环飞轮画圈（Circular Jog Wheel）无感检测与角度跟踪器。
public struct TVRemoteJogWheelTracker: Sendable, Equatable {
    public static let minimumSegmentLength: Double = 5.0
    public static let activationWindingRadians: Double = 0.75
    public static let minimumVerticalSpanPoints: Double = 18.0
    private static let windowCapacity = 24

    public private(set) var isCircularJogActive = false
    private var samples: [CGPoint] = []
    private var cumulativeWinding: Double = 0

    public init() {}

    public mutating func reset() {
        isCircularJogActive = false
        samples.removeAll(keepingCapacity: true)
        cumulativeWinding = 0
    }

    public mutating func consume(point: CGPoint) -> Double? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        if let last = samples.last {
            let dx = Double(point.x - last.x)
            let dy = Double(point.y - last.y)
            let dist = hypot(dx, dy)
            guard dist >= Self.minimumSegmentLength else {
                return isCircularJogActive ? 0 : nil
            }
            if samples.count >= 2 {
                let prev = samples[samples.count - 2]
                let pdx = Double(last.x - prev.x)
                let pdy = Double(last.y - prev.y)
                let turn = atan2(pdx * dy - pdy * dx, pdx * dx + pdy * dy)
                if abs(turn) > 2.2 {
                    if !isCircularJogActive { cumulativeWinding = 0 }
                } else if !isCircularJogActive {
                    if cumulativeWinding * turn < 0 && abs(turn) > 0.25 {
                        cumulativeWinding *= 0.35
                    }
                    cumulativeWinding += turn
                }
            }
        }

        samples.append(point)
        if samples.count > Self.windowCapacity {
            samples.removeFirst(samples.count - Self.windowCapacity)
        }

        if !isCircularJogActive, samples.count >= 5 {
            var minY = Double.greatestFiniteMagnitude
            var maxY = -Double.greatestFiniteMagnitude
            var minX = Double.greatestFiniteMagnitude
            var maxX = -Double.greatestFiniteMagnitude
            for p in samples {
                minX = min(minX, Double(p.x)); maxX = max(maxX, Double(p.x))
                minY = min(minY, Double(p.y)); maxY = max(maxY, Double(p.y))
            }
            if (maxY - minY) >= Self.minimumVerticalSpanPoints,
               (maxX - minX) >= Self.minimumVerticalSpanPoints,
               abs(cumulativeWinding) >= Self.activationWindingRadians {
                isCircularJogActive = true
            }
        }

        guard isCircularJogActive, samples.count >= 3 else { return nil }
        let center = boundingCenter()
        let prev = samples[samples.count - 2]
        let curr = samples[samples.count - 1]
        let v1x = Double(prev.x) - center.x
        let v1y = Double(prev.y) - center.y
        let v2x = Double(curr.x) - center.x
        let v2y = Double(curr.y) - center.y
        guard hypot(v1x, v1y) > 2, hypot(v2x, v2y) > 2 else { return 0 }
        let dTheta = atan2(v1x * v2y - v1y * v2x, v1x * v2x + v1y * v2y)
        return min(max(-0.65, dTheta), 0.65)
    }

    private func boundingCenter() -> (x: Double, y: Double) {
        var minX = Double.greatestFiniteMagnitude, maxX = -Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude, maxY = -Double.greatestFiniteMagnitude
        for p in samples {
            let x = Double(p.x), y = Double(p.y)
            if x < minX { minX = x }; if x > maxX { maxX = x }
            if y < minY { minY = y }; if y > maxY { maxY = y }
        }
        return ((minX + maxX) * 0.5, (minY + maxY) * 0.5)
    }
}

/// tvOS 焦点驻留驱动的首播投机预热（Speculative Warm-Start）分级策略。
public enum TVSpeculativeWarmStartPolicy {
    public static let dwellDurationMilliseconds: Int = 350
    public static let repeatCooldownSeconds: TimeInterval = 45.0

    public static func allowsSpeculativeWarmStart(for sourceType: MusicSourceType) -> Bool {
        switch sourceType {
        case .synology, .qnap,
             .webdav, .smb, .ftp, .sftp, .nfs, .upnp,
             .jellyfin, .emby, .plex,
             .subsonic, .navidrome, .airsonic, .gonic, .zspace,
             .fnMusic, .daoliyu, .songloft,
             .audiobookshelf, .synologyAudioStation, .tingReader:
            return true
        case .local, .appleMusic, .appleMusicLibrary,
             .ugreen, .fnos,
             .openList, .s3,
             .baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox,
             .drime, .infiniCloud, .pan115, .pan123, .guangya, .pcloud:
            return false
        }
    }
}

/// 线程安全有界预热冷却闸门。
public final class TVSpeculativeWarmStartGate: Sendable {
    private struct State {
        var timestamps: [String: TimeInterval] = [:]
    }

    private let capacity: Int
    private let cooldown: TimeInterval
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(
        capacity: Int = 128,
        cooldown: TimeInterval = TVSpeculativeWarmStartPolicy.repeatCooldownSeconds
    ) {
        self.capacity = max(8, capacity)
        self.cooldown = max(1, cooldown)
    }

    public func tryAcquire(key: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard !key.isEmpty, now.isFinite else { return false }
        return state.withLock { state in
            if let last = state.timestamps[key], now - last < cooldown {
                return false
            }
            state.timestamps[key] = now
            if state.timestamps.count > capacity {
                let expiredCutoff = now - cooldown
                state.timestamps = state.timestamps.filter { $0.value >= expiredCutoff }
                while state.timestamps.count > capacity,
                      let oldest = state.timestamps.min(by: { $0.value < $1.value })?.key {
                    state.timestamps.removeValue(forKey: oldest)
                }
            }
            return true
        }
    }

    public func release(key: String) {
        state.withLock { state in
            _ = state.timestamps.removeValue(forKey: key)
        }
    }
}
