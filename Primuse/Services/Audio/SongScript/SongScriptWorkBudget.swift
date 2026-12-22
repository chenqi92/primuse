import Foundation

/// 整首分析的工作预算：按占空比让出 CPU（干 x 秒就歇 x·(1/占空比 − 1) 秒），发热到 serious 以上停住，
/// 取消时立刻叫醒并打断解码。QoS 只管优先级不管用量，所以解码加分析一起记账。
final class SongScriptWorkBudget: @unchecked Sendable {
    private let lock = NSCondition()
    private var cancelled = false
    private var dutyCycle: Double
    private var workStarted = ProcessInfo.processInfo.systemUptime
    private var bridge: FFmpegDecoderBridge?
    private let thermalState: @Sendable () -> ProcessInfo.ThermalState
    /// 发热停住时多久看一次。
    static let thermalPoll: TimeInterval = 2

    init(
        dutyCycle: Double,
        thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }
    ) {
        self.dutyCycle = min(max(dutyCycle, 0.01), 1)
        self.thermalState = thermalState
    }

    /// 当前歌接手了「下一首」的任务时提速。
    func raise(to value: Double) {
        lock.lock()
        dutyCycle = max(dutyCycle, min(value, 1))
        lock.broadcast()
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        bridge?.cancel()
        lock.broadcast()
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func install(_ value: FFmpegDecoderBridge?) {
        lock.lock()
        bridge = value
        if cancelled { bridge?.cancel() }
        lock.unlock()
    }

    func check() throws {
        if isCancelled { throw CancellationError() }
    }

    func beginWork() {
        lock.lock()
        workStarted = ProcessInfo.processInfo.systemUptime
        lock.unlock()
    }

    /// 每处理一块调用一次：先看发热，再按占空比歇一会儿。
    func pace() throws {
        lock.lock()
        defer { lock.unlock() }
        while !cancelled, thermalState().rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            _ = lock.wait(until: Date(timeIntervalSinceNow: Self.thermalPoll))
            // The thermal pause already yielded the CPU. Charging it as work
            // would turn a two-second wait into a minute at the 3% playback limit.
            workStarted = ProcessInfo.processInfo.systemUptime
        }
        if cancelled { throw CancellationError() }
        let work = ProcessInfo.processInfo.systemUptime - workStarted
        let effectiveDuty = PlaybackResourcePriorityController.effectiveBackgroundDutyCycle(base: dutyCycle)
        if work >= 0.005, effectiveDuty < 1 {
            let deadline = ProcessInfo.processInfo.systemUptime + work * (1 / effectiveDuty - 1)
            while !cancelled {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { break }
                _ = lock.wait(until: Date(timeIntervalSinceNow: remaining))
            }
            if cancelled { throw CancellationError() }
            workStarted = ProcessInfo.processInfo.systemUptime
        }
    }
}
