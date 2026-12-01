import Foundation
import PrimuseKit
#if os(iOS)
import CoreMotion
import UIKit
#endif

/// 睡眠定时运行时的轻量化摇一摇监听器（仅 iOS 在睡眠倒计时启用且用户打开开关时运行，空闲 0 耗电）。
/// 播客、有声书、电台、音乐与环境音共用同一套延长逻辑。
@MainActor
final class SleepTimerShakeExtender {
    static let shared = SleepTimerShakeExtender()

    private var lastExtendedAt: Date?
    #if os(iOS)
    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.welape.yuanyin.sleep-shake"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    #endif

    private init() {}

    func sync(
        activeEndDate: Date?,
        enabled: Bool,
        onExtend: @escaping @MainActor () -> Void
    ) {
        #if os(iOS)
        guard enabled, activeEndDate != nil, motionManager.isDeviceMotionAvailable else {
            stop()
            return
        }
        if motionManager.isDeviceMotionActive { return }
        motionManager.deviceMotionUpdateInterval = 0.1
        motionManager.startDeviceMotionUpdates(to: motionQueue) { motion, _ in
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
        #else
        _ = (activeEndDate, enabled, onExtend)
        #endif
    }

    func stop() {
        #if os(iOS)
        if motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
        #endif
    }

    /// 根据策略判断是否应延长并记录防抖时间戳；返回 true 表示已放行延长。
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
}
