import Foundation
import PrimuseKit
#if os(iOS)
import CoreMotion
import UIKit
#endif

/// 摇一摇延长睡眠定时(默认关,仅 iOS)。Core Motion 只在摇了能算数的那一段开:定时进了最后几分钟
/// (含到点前的渐弱)并且正在播放;还没到就先关着,等到那时再判一次。暂停、取消、到点、摇一下延长到
/// 窗口之外,都会关掉(`SleepTimerShakeExtendPolicy.listening`)。
@MainActor
final class SleepTimerShakeExtender {
    static let shared = SleepTimerShakeExtender()

    private var lastExtendedAt: Date?
    /// 上一次判下来的结果;测试看它。
    private(set) var listening: SleepTimerShakeListening = .off
    /// 还没进最后几分钟时,等到那时再判一次。
    private var windowTask: Task<Void, Never>?
    #if os(iOS)
    /// 第一次真要开传感器时才建:多数人不开这个开关。
    private var motionManager: CMMotionManager?
    private lazy var motionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.welape.yuanyin.sleep-shake"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    #endif

    private init() {}

    /// 按此刻的定时、开关与播放状态开关传感器。`resync` 在等到最后几分钟时调,由调用方带着当时的状态
    /// 再来一次 `sync`;`onExtend` 在窗口里摇了一下时调。
    func sync(
        activeEndDate: Date?,
        enabled: Bool,
        isPlaying: Bool,
        now: Date = Date(),
        resync: @escaping @MainActor () -> Void,
        onExtend: @escaping @MainActor () -> Void
    ) {
        #if os(iOS)
        let decision = SleepTimerShakeExtendPolicy.listening(
            isEnabled: enabled,
            endDate: activeEndDate,
            isPlaying: isPlaying,
            now: now
        )
        listening = decision
        windowTask?.cancel()
        windowTask = nil
        switch decision {
        case .off:
            stopMotionUpdates()
        case .waiting(let delay):
            stopMotionUpdates()
            windowTask = Task {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                resync()
            }
        case .listening:
            startMotionUpdates(onExtend: onExtend)
        }
        #else
        _ = (activeEndDate, enabled, isPlaying, now, resync, onExtend)
        #endif
    }

    func stop() {
        windowTask?.cancel()
        windowTask = nil
        listening = .off
        #if os(iOS)
        stopMotionUpdates()
        #endif
    }

    func consumeShakeIfEligible(endDate: Date?, now: Date = Date()) -> Bool {
        guard let endDate else { return false }
        let remaining = endDate.timeIntervalSince(now)
        guard SleepTimerShakeExtendPolicy.shouldExtend(
            remaining: remaining,
            lastExtendedAt: lastExtendedAt,
            now: now
        ) else { return false }
        lastExtendedAt = now
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        return true
    }

    func resetCooldownForTesting() {
        lastExtendedAt = nil
    }

    #if os(iOS)
    private func startMotionUpdates(onExtend: @escaping @MainActor () -> Void) {
        let manager = motionManager ?? CMMotionManager()
        motionManager = manager
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 0.1
        manager.startDeviceMotionUpdates(to: motionQueue, withHandler: Self.motionHandler(onExtend: onExtend))
    }

    /// 传感器在后台队列上回调。闭包写在主 actor 的方法里会继承隔离，第一份数据到达就断言闪退，
    /// 所以放在 nonisolated 的静态方法里创建，只有真要延长时才回主线程。
    nonisolated static func motionHandler(
        onExtend: @escaping @MainActor @Sendable () -> Void
    ) -> CMDeviceMotionHandler {
        return { motion, _ in
            guard let acc = motion?.userAcceleration else { return }
            guard SleepTimerShakeExtendPolicy.exceedsThreshold(
                userAccelerationX: acc.x,
                y: acc.y,
                z: acc.z
            ) else { return }
            Task { @MainActor in
                onExtend()
            }
        }
    }

    private func stopMotionUpdates() {
        guard let motionManager, motionManager.isDeviceMotionActive else { return }
        motionManager.stopDeviceMotionUpdates()
    }
    #endif
}
