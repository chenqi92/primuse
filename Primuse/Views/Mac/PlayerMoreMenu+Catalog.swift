import Foundation
import PrimuseKit

/// Mac 播放器「相似歌曲」浮层(`MacSimilarSongsPopover`)的数据与合并规则(U13)。
/// 不包平台条件,让 iOS 测试目标直接覆盖三态一致性与「目录答不了时走一次占用、仍答不了不显示成没有相似歌」。
enum MacSimilarSongsPopoverRows {
    /// 合并去重后的展示行。`affinity` 统一到 0~1,本地分按 120 软上限折算。
    struct Row: Identifiable, Equatable {
        let song: Song
        let affinity: Double
        var id: String { song.id }
        var score: Int { min(99, max(1, (affinity * 100).rounded().finiteInt(or: 1))) }
    }

    /// 本地特征相似候选(至多 30 首)。歌曲模型不在内存里时在曲库目录特征表上算,答不了才走一次 `.userAction` 占用;
    /// 连占用也等不到时返回 nil(调用方保持加载态,不把答不了当成「没有相似的歌」)。
    @MainActor
    static func localRows(
        for seed: Song,
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared
    ) async -> [Row]? {
        guard let results = await MusicDiscoveryEngine.similarSongsAnswer(
            to: seed,
            in: library,
            history: history,
            limit: 30,
            fallback: .hold(.userAction)
        ) else {
            return nil
        }
        return results.map { result in
            Row(song: result.song, affinity: min(1.0, max(0.0, result.score / 120.0)))
        }
    }

    /// Last.fm 对回曲库用的候选池:歌曲模型不在内存里时流式读目录(`SimilarTrackLibrary.answering`),
    /// 目录答不了才走一次 `.userAction` 占用。
    @MainActor
    static func similarPool(in library: MusicLibrary) async -> SimilarTrackLibrary? {
        await SimilarTrackLibrary.answering(library, fallback: .hold(.userAction))
    }

    /// 合并本地特征相似与 Last.fm 听众重叠候选(同 id 取较高匹配度,同分按标题本地化升序)。
    static func mergedRows(
        localRows: [Row],
        lastFmCandidates: [SimilarTracksCandidate]
    ) -> [Row] {
        var byID: [String: Row] = [:]
        for row in localRows {
            if row.affinity >= (byID[row.song.id]?.affinity ?? -1) {
                byID[row.song.id] = row
            }
        }
        for candidate in lastFmCandidates {
            guard let song = candidate.librarySong else { continue }
            let affinity = min(1.0, max(0.0, candidate.match))
            if affinity >= (byID[song.id]?.affinity ?? -1) {
                byID[song.id] = Row(song: song, affinity: affinity)
            }
        }
        return byID.values.sorted {
            $0.affinity != $1.affinity
                ? $0.affinity > $1.affinity
                : $0.song.title.localizedCompare($1.song.title) == .orderedAscending
        }
    }
}
