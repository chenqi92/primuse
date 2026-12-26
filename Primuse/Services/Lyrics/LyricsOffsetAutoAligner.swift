#if !os(tvOS)
import Foundation
import PrimuseKit

/// 播放页「歌词时间」面板的「自动对齐」:拿本机已有的这首歌的声音(缓存、本地文件,或者卡拉OK
/// 已经分离好的人声),估出整份歌词该挪多少秒。和逐字对齐一样,绝不为了它去下载。
enum LyricsOffsetAutoAligner {
    enum Outcome: Equatable, Sendable {
        /// 估出来了:`delay` 是该存的偏移,正数是歌词往后挪。
        case estimate(delay: TimeInterval, confidence: Double)
        /// 本机没有这首歌的声音。
        case notCached
        /// 有声音,但听不出来:纯音乐、伴奏盖过人声,或者歌词从头到尾没有停顿可比。
        case inconclusive
    }

    /// `lines` 是没按偏移挪过的歌词,已换到这一段自己的时间轴(和解出来的声音同一个起点)。
    /// 解码和分析都在主线程外;调用的任务取消时跟着停。
    @MainActor
    static func align(song: Song, lines: [LyricLine], sourceManager: SourceManager?) async -> Outcome {
        let hasStem = FileManager.default.fileExists(atPath: KaraokeSeparationService.stemURL(for: song).path)
        return await align(
            song: song,
            lines: lines,
            hasStem: hasStem,
            loadAudioFile: {
                await WordLyricsAlignmentService.localAudioFile(for: song, sourceManager: sourceManager)
            },
            analyze: { song, audioFile in
                guard let audio = try? WordLyricsAudioLoader.load(song: song, audioFile: audioFile),
                      !Task.isCancelled else { return .inconclusive }
                let envelope = await BundledLyricAlignerService.shared.analyzeOffsetEnvelope(
                    samples: audio.samples,
                    sampleRate: audio.sampleRate
                )
                guard !Task.isCancelled,
                      let estimate = LyricsGlobalOffsetEstimator.estimate(
                          envelope: envelope,
                          lines: lines
                      ) else { return .inconclusive }
                return .estimate(delay: estimate.delay, confidence: estimate.confidence)
            }
        )
    }

    @MainActor
    static func align(
        song: Song,
        lines: [LyricLine],
        hasStem: Bool,
        loadAudioFile: @MainActor () async -> KaraokeAudioFile?,
        analyze: @escaping @Sendable (Song, KaraokeAudioFile?) async -> Outcome
    ) async -> Outcome {
        guard LyricsGlobalOffsetEstimator.hasComparableStructure(lines: lines) else { return .inconclusive }
        guard !song.isStreamDescriptor else { return .notCached }
        let audioFile = await loadAudioFile()
        defer {
            if let audioFile, audioFile.removeAfterDecoding {
                try? FileManager.default.removeItem(at: audioFile.url)
            }
        }
        guard hasStem || audioFile != nil else { return .notCached }
        guard !Task.isCancelled else { return .inconclusive }
        // 分析在主线程外跑 Core ML, 首次单独调用也要挂上前后台与温控监听并记下 App 实例。
        WordLyricsAlignmentRuntimeGate.shared.ensureObservingLifecycle()

        let work = Task.detached(priority: .userInitiated) { () -> Outcome in
            await analyze(song, audioFile)
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}
#endif
