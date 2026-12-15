import PrimuseKit
import SwiftUI

/// 「播放时间段」「铃声与导出」两页共用的「试听开头 / 试听结尾」,规则见 `SongRangeEditorPolicy`。
///
/// 编辑的不是在放的那首时,音乐先放起来再跳。这首此刻跳不动(边下边放的还没缓存完整)时记下来、能跳了
/// 自动跳,期间写一句说明。开着播放时间段、选段落在外面时不往里拉,说明怎么办。
struct SongRangePreviewButtons: View {
    let song: Song
    let range: SongPlaybackRange
    /// 预览的就是播放时间段本身:刚改的时间段播放器稍后才换上,不拿旧的去拦。
    var isEditingPlayRange = false

    @Environment(AudioPlayerService.self) private var player
    @State private var notice: Notice?
    @State private var isStarting = false
    @State private var previewTask: Task<Void, Never>?

    private enum Notice {
        case waiting
        case outsidePlayRange

        var text: String {
            switch self {
            case .waiting: String(localized: "playback_range_preview_waiting")
            case .outsidePlayRange: String(localized: "playback_range_preview_outside")
            }
        }
    }

    private var isCurrentSong: Bool { player.currentSong?.id == song.id }
    /// 只替音乐开播:有声书、播客一开播就挪了收听位置。
    private var canStartPlayback: Bool { SongPlaybackRangeAvailability.supports(song) }

    var body: some View {
        if SongRangeEditorPolicy.offersPreview(isCurrentSong: isCurrentSong, canStartPlayback: canStartPlayback) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Button { preview(.start) } label: {
                        Label(String(localized: "playback_range_preview_start"), systemImage: "play.fill")
                    }
                    Button { preview(.end) } label: {
                        Label(String(localized: "playback_range_preview_end"), systemImage: "forward.end.fill")
                    }
                }
                .rangeEditorButtonStyle(small: false)
                .disabled(isStarting)
                if let notice {
                    Text(verbatim: notice.text)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .onDisappear { previewTask?.cancel() }
        }
    }

    private func preview(_ edge: SongPlaybackRangePolicy.Edge) {
        let target = SongRangeEditorPolicy.previewTarget(edge, of: range)
        previewTask?.cancel()
        notice = nil
        previewTask = Task { await run(to: target) }
    }

    private func run(to target: TimeInterval) async {
        // 只在点下去的那一刻替它开播:等着的时候换成了别的歌,不再把它放回来。
        var mayStartPlayback = true
        while !Task.isCancelled {
            switch action(for: target) {
            case .seek(let time):
                notice = nil
                player.seek(to: time, startPlaying: true)
                return
            case .waitThenSeek:
                notice = .waiting
                try? await Task.sleep(for: .milliseconds(500))
            case .playThenSeek:
                guard mayStartPlayback, !isStarting else {
                    notice = nil
                    return
                }
                isStarting = true
                // 开播不跟着这次试听一起取消:点了另一颗键或关掉面板,这首照样放起来。
                await Task { await player.play(song: song) }.value
                isStarting = false
                // 没放起来(源连不上、跳到了别的歌)就不再跳。
                guard isCurrentSong else { return }
            case .outsidePlayRange:
                notice = .outsidePlayRange
                return
            case .unavailable:
                notice = nil
                return
            }
            mayStartPlayback = false
        }
    }

    private func action(for target: TimeInterval) -> SongRangeEditorPolicy.PreviewAction {
        SongRangeEditorPolicy.previewAction(
            target: target,
            isCurrentSong: isCurrentSong,
            canStartPlayback: canStartPlayback,
            seekIsDeferred: player.currentSongSeekIsDeferred,
            playRange: isEditingPlayRange ? nil : player.currentSong?.appliedPlaybackRange
        )
    }
}

/// 不知道这首歌多长时两页只剩的这一块。先像放歌时那样补读一次标签把时长量出来,量出来就交给编辑页;
/// 量不出来说明一句。能替它开播的(音乐)给一颗「播放」:放起来播放器就知道多长了。
struct SongRangeUnknownLength: View {
    let song: Song
    @Binding var measuredDuration: TimeInterval

    @Environment(AudioPlayerService.self) private var player
    @State private var isMeasuring = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isMeasuring {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("playback_range_measuring_duration")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("playback_range_unknown_duration")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if player.currentSong?.id != song.id, SongPlaybackRangeAvailability.supports(song) {
                Button {
                    Task { await player.play(song: song) }
                } label: {
                    Label(String(localized: "play"), systemImage: "play.fill")
                }
                .rangeEditorButtonStyle(small: false)
            }
        }
        .task(id: song.id) {
            let measured = await SongLengthProbe.measure(song)
            if measured > 0 { measuredDuration = measured }
            isMeasuring = false
        }
    }
}

/// 量一首歌多长。编辑页拿到的是打开前的那份,曲库里可能已经有了;没有就补读一次标签,和放歌时补读
/// 同一条路(只读需要的片段,读过、读不出的不再读),读完再看曲库。量不出来是 0。
private enum SongLengthProbe {
    @MainActor
    static func measure(_ song: Song) async -> TimeInterval {
        if let known = storedDuration(of: song) { return known }
        _ = await AppServices.shared.metadataBackfill.rereadTagsForPlayback(
            songID: song.id,
            expectedSourceID: song.sourceID,
            awaitsCachedArtwork: false
        )
        return storedDuration(of: song) ?? 0
    }

    @MainActor
    private static func storedDuration(of song: Song) -> TimeInterval? {
        guard let duration = AppServices.shared.musicLibrary.storedSong(id: song.id)?.duration,
              duration.isFinite, duration > 0 else { return nil }
        return duration
    }
}

extension View {
    /// 编辑页里的小按钮: Mac 上是弹框统一的按钮, 不混系统的带边框按钮。
    @ViewBuilder
    func rangeEditorButtonStyle(small: Bool = true) -> some View {
        #if os(macOS)
        buttonStyle(.macSheet)
        #else
        if small {
            buttonStyle(.bordered).controlSize(.small)
        } else {
            buttonStyle(.bordered)
        }
        #endif
    }
}
