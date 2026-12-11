@preconcurrency import AVFoundation
import Foundation
import PrimuseKit
import SoundAnalysis

/// 系统声音分类器（SoundAnalysis 内置 `version1`）的包装：和整首分析同一次解码，把 22050 Hz 单声道缓冲
/// 直接喂进流式分析器，3 秒一个窗、不重叠（4 分钟 80 个窗）。每个窗只留 `SongScriptSoundCue` 那 12 项的置信度。
///
/// 分类器起不来（例如某台设备上没有模型）或者中途报错，就当没有标签：剧本照常出，角色交回实时规则。
/// 三端编译期都能用（iOS 18、tvOS 17、macOS 15）；Apple TV 实机上能不能加载模型没有验证过。
final class SongScriptSoundTagger {
    static let windowSeconds = 3.0

    private let analyzer: SNAudioStreamAnalyzer
    private let collector: Collector
    private var framePosition: AVAudioFramePosition = 0

    init?(format: AVAudioFormat) {
        guard let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return nil }
        request.windowDuration = CMTime(seconds: Self.windowSeconds, preferredTimescale: 48_000)
        request.overlapFactor = 0
        let analyzer = SNAudioStreamAnalyzer(format: format)
        let collector = Collector()
        do {
            try analyzer.add(request, withObserver: collector)
        } catch {
            return nil
        }
        self.analyzer = analyzer
        self.collector = collector
    }

    /// 交进来的缓冲会被调用方复用，这里拷一份再交给分析器。
    func analyze(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, !collector.failed,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength),
              let source = buffer.floatChannelData?[0], let destination = copy.floatChannelData?[0] else { return }
        copy.frameLength = buffer.frameLength
        destination.update(from: source, count: Int(buffer.frameLength))
        analyzer.analyze(copy, atAudioFramePosition: framePosition)
        framePosition += AVAudioFramePosition(buffer.frameLength)
    }

    /// 收尾，交出所有窗口（时间相对第一个样本）；中途失败过就是 nil。
    func finish() -> [SongScriptCueWindow]? {
        analyzer.completeAnalysis()
        return collector.failed ? nil : collector.windows
    }

    private final class Collector: NSObject, SNResultsObserving, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [SongScriptCueWindow] = []
        private var didFail = false

        var windows: [SongScriptCueWindow] {
            lock.lock()
            defer { lock.unlock() }
            return stored.sorted { $0.start < $1.start }
        }

        var failed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return didFail
        }

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            let start = result.timeRange.start.seconds
            let duration = result.timeRange.duration.seconds
            let window = SongScriptCueWindow(
                start: start.isFinite ? start : 0,
                duration: duration.isFinite ? duration : SongScriptSoundTagger.windowSeconds
            ) { label in
                result.classification(forIdentifier: label).map { Double($0.confidence) }
            }
            lock.lock()
            stored.append(window)
            lock.unlock()
        }

        func request(_ request: SNRequest, didFailWithError error: Error) {
            lock.lock()
            didFail = true
            lock.unlock()
        }

        func requestDidComplete(_ request: SNRequest) {}
    }
}
