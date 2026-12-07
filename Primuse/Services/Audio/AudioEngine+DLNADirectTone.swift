import AVFoundation
import Foundation
import PrimuseKit

/// `NSMapTable` 的值要是对象。
final class SmartSpeedCutsBox: Sendable {
    let cuts: [SmartSpeedCut]
    init(_ cuts: [SmartSpeedCut]) { self.cuts = cuts }
}

/// 输出图引擎的编号，配置变化通知靠它认出是哪张图发的。编号只增不复用：
/// 旧图释放后新图分到同一个地址，也不会被当成旧图。
struct AudioEngineGraphToken: Equatable, Sendable {
    let generation: UInt64
}

/// `AVAudioEngineConfigurationChange` 在 Core Audio 自己的线程上发出。换输出设备、
/// 改采样率时，旧引擎可能正释放到一半，这时取到的强引用并不能让它多活；回调要是把
/// 引擎带进 Task、过后再释放，释放的就是已经销毁的对象（1.11.3(99) Mac 闪退）。
/// 所以回调只在发出线程上当场把引擎换成编号，之后只传编号。
final class AudioEngineGraphRegistry: @unchecked Sendable {
    static let shared = AudioEngineGraphRegistry()

    private let lock = NSLock()
    private var nextGeneration: UInt64 = 1
    private var liveGraphs: [ObjectIdentifier: UInt64] = [:]

    func register(_ engine: AVAudioEngine) -> AudioEngineGraphToken {
        lock.lock()
        defer { lock.unlock() }
        let generation = nextGeneration
        nextGeneration += 1
        liveGraphs[ObjectIdentifier(engine)] = generation
        return AudioEngineGraphToken(generation: generation)
    }

    func unregister(_ engine: AVAudioEngine) {
        lock.lock()
        defer { lock.unlock() }
        liveGraphs.removeValue(forKey: ObjectIdentifier(engine))
    }

    /// 只在通知回调里同步调用：不留 `object` 的引用，也不把它交给别的线程。
    func token(forNotificationObject object: Any?) -> AudioEngineGraphToken? {
        guard let object else { return nil }
        let identifier = ObjectIdentifier(object as AnyObject)
        lock.lock()
        defer { lock.unlock() }
        return liveGraphs[identifier].map(AudioEngineGraphToken.init(generation:))
    }
}

extension AudioEngine {
    /// 判断当前直通图是否可挂载单级 64-bit 高频柔化节点。
    ///
    /// 关闭（`.off`）或 DoP DSD 原码载波时绝不挂载，保持 `playerNode → outputNode` 纯净直连。
    func canInsertDirectToneNode(
        outputMode: AudioOutputMode,
        isDSDCarrier: Bool,
        format: AVAudioFormat?
    ) -> Bool {
        guard outputMode == .highFidelity,
              !isDSDCarrier,
              directTrebleRollOff != .off else {
            return false
        }
        guard let candidate = format ?? engine?.outputNode.inputFormat(forBus: 0) else {
            return true
        }
        return candidate.commonFormat == .pcmFormatFloat32
            && !candidate.isInterleaved
            && candidate.channelCount > 0
            && candidate.channelCount <= 8
            && candidate.sampleRate > DLNAReceiverTrebleRollOff.shelfFrequencyHz * 2.02
    }

    func connectDirectOutputWithToneFilter(
        _ eng: AVAudioEngine,
        player: AVAudioPlayerNode,
        format: AVAudioFormat
    ) throws {
        let toneNode = ParametricEqualizerUnit.makeNode()
        eng.attach(toneNode)
        if let unit = toneNode.auAudioUnit as? ParametricEqualizerUnit {
            unit.mailbox.publish(directTrebleRollOff.renderConfiguration(sampleRate: format.sampleRate))
        }
        try Self.connect(player, to: toneNode, format: format, in: eng)
        try Self.connect(toneNode, to: eng.outputNode, format: format, in: eng)
        self.directToneNode = toneNode
        self.appliedDirectToneActive = true
    }

    func publishDirectToneConfiguration() {
        guard let toneNode = directToneNode,
              let unit = toneNode.auAudioUnit as? ParametricEqualizerUnit else { return }
        let rate = outputFormat?.sampleRate ?? observedOutputSampleRate
        unit.mailbox.publish(directTrebleRollOff.renderConfiguration(sampleRate: max(44_100, rate)))
    }

    /// 更新直通路径的高频柔化档位。
    ///
    /// - 返回 `true` 表示需要外层在播放中无缝重建一次直通图（例如 `.off ↔ .gentle` 切换节点拓扑）；
    /// - 返回 `false` 表示已通过无锁邮箱实时平滑交叉淡变生效（例如 `.gentle ↔ .warm`），或当前非直通图。
    @discardableResult
    func updateDirectTrebleRollOff(_ rollOff: DLNAReceiverTrebleRollOff) -> Bool {
        guard directTrebleRollOff != rollOff else { return false }
        directTrebleRollOff = rollOff
        guard isSetUp, outputMode == .highFidelity, !usesDSDCarrier, !usesAirPlaySampleBufferBackend else {
            return false
        }
        let wantsNode = canInsertDirectToneNode(
            outputMode: outputMode,
            isDSDCarrier: usesDSDCarrier,
            format: outputFormat
        )
        if wantsNode == appliedDirectToneActive {
            publishDirectToneConfiguration()
            return false
        }
        return true
    }
}
