import Foundation

/// 整首歌的离线分析入口：22050 Hz 单声道 Float 样本按块流式喂进来（`append`），最后 `finish()` 得到剧本。
/// 不留样本，只留逐帧特征（4 分钟约 1 MB，`finish()` 之后随分析器一起释放）。不是线程安全的，只在一个串行队列上用。
public final class SongScriptAnalyzer {
    public static let sampleRate = SongScriptFeatureExtractor.sampleRate
    /// 超过这么长不分析（20 分钟）：逐帧特征会太大，这类曲目多是串烧或现场整场。
    public static let maximumDuration = SongScriptAnalysisPolicy.maximumDuration
    /// 有声的部分短于这么长不出剧本。
    public static let minimumDuration = SongScriptAnalysisPolicy.minimumDuration

    /// 第一个样本对应的歌曲时间（设了播放时间段时是段的起点）。
    public let startTime: TimeInterval
    private let extractor = SongScriptFeatureExtractor()
    private var exceeded = false

    public init(startTime: TimeInterval = 0) {
        self.startTime = startTime
    }

    /// 已经喂进来的长度（秒）。
    public var analyzedDuration: TimeInterval {
        Double(extractor.sampleCount) / Self.sampleRate
    }

    /// 超过上限以后的样本直接丢掉，`finish()` 也不会出剧本。
    public func append(_ samples: UnsafeBufferPointer<Float>) {
        guard !exceeded else { return }
        let room = Int(Self.maximumDuration * Self.sampleRate) - extractor.sampleCount
        guard samples.count <= room else {
            exceeded = true
            return
        }
        extractor.append(samples)
    }

    public func append(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { append($0) }
    }

    public func finish() -> SongScript? {
        guard !exceeded else { return nil }
        let frameRate = SongScriptFeatureExtractor.frameRate
        let audible = extractor.totalDB.map { $0 > -60 }
        let audibleFrames = audible.filter { $0 }.count
        guard Double(audibleFrames) / frameRate >= Self.minimumDuration,
              let grid = SongScriptBeatTracker.estimate(
                  onset: extractor.onset, body: extractor.onsetBody, audible: audible, frameRate: frameRate
              ) else { return nil }
        let onset = SongScriptBeatTracker.normalizedOnset(extractor.onset, frameRate: frameRate)
        let low = SongScriptBeatTracker.normalizedOnset(extractor.onsetLow, frameRate: frameRate)
        let features = SongScriptBeatFeatures(beats: grid.beatFrames, features: extractor, onset: onset, lowOnset: low)
        let novelty = SongScriptSegmenter.novelty(features)
        let meter = SongScriptBeatTracker.downbeatPhase(
            chromaChange: features.chromaChange, lowOnset: features.lowOnset, novelty: novelty
        )
        let cuts = SongScriptSegmenter.boundaries(novelty: novelty, beatsPerBar: meter.beatsPerBar, phase: meter.phase)
        let ranges = zip(cuts, cuts.dropFirst()).map { $0..<$1 }
        let groups = SongScriptSegmenter.groups(segments: ranges, features: features, beatsPerBar: meter.beatsPerBar)
        let labeled = SongScriptSectionLabeler.label(
            ranges: ranges, groups: groups, features: features, beatsPerBar: meter.beatsPerBar
        )
        let times = grid.beatFrames.map { startTime + extractor.frameTime($0) }
        return SongScript(
            startTime: startTime,
            endTime: startTime + analyzedDuration,
            tempo: grid.tempo,
            tempoStability: grid.stability,
            beatsReliable: grid.reliable,
            beatsPerBar: meter.beatsPerBar,
            downbeatPhase: meter.phase,
            beatTimes: times,
            loudness: labeled.loudness,
            segments: labeled.segments,
            climaxes: labeled.climaxes
        )
    }
}
