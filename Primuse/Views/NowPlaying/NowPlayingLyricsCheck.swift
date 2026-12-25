#if os(iOS)
import PrimuseKit
import SwiftUI

/// 播放页上检查正在放的这首歌词对不对得上（规则见 `LyricsPlaybackCheckPolicy`），对不上时在顶上说一句。
/// 设置 › 歌词设置 ›「歌词对不上时」：询问（默认）/ 直接校准 / 不检查。
///
/// 放到第 15 秒还是这一首、手里有它带时间的歌词时查一次，每首只查一次（`LyricsPlaybackCheckRecords`）：
/// 1. 只看文字就能断定整份不是这首（或不是这个版本）的：提示换一份，打开「歌词来源」。
/// 2. 本机有这首歌的声音（本地文件、已缓存、卡拉OK分好的人声）时，听人声估歌词整体快了还是慢了；
///    已经手动挪过的、Apple Music 和流媒体、低电量模式下不听。听不出来的不提示。
struct NowPlayingLyricsCheck: ViewModifier {
    let song: Song?
    /// 播放页手里没按偏移挪过的歌词，和它是哪一首的（同 `NowPlayingTimingPanel`）。
    let lines: [LyricLine]
    let linesSongID: String?
    /// 提示条离播放页顶端多远（状态栏和把手以下）。
    let topInset: CGFloat
    /// 在这里记下提示条露没露着：同一块地方的别的提示（`SongRadioPageNotice`）先让开。
    let presentation: NowPlayingLyricsPresentation

    @Environment(AudioPlayerService.self) private var player
    @Environment(SourceManager.self) private var sourceManager
    @AppStorage(LyricsPlaybackCheckPolicy.modeKey)
    private var modeRawValue = LyricsPlaybackCheckPolicy.defaultMode.rawValue
    @State private var finding: NowPlayingLyricsFinding?
    @State private var sourcesSong: Song?

    /// 放到这时候还是这一首才查：连着跳歌时不为每一首都去听。
    private static let settleDelay: Duration = .seconds(15)

    private var mode: LyricsPlaybackCheckPolicy.Mode { LyricsPlaybackCheckPolicy.mode(rawValue: modeRawValue) }

    private struct CheckKey: Equatable {
        var songID: String?
        var linesSongID: String?
        var lineCount: Int
        var mode: String
    }

    private var showsPrompt: Bool { finding != nil && finding?.songID == song?.id }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let finding, showsPrompt {
                    NowPlayingLyricsCheckPrompt(finding: finding) { handle($0, finding: finding) }
                        .padding(.horizontal, 16)
                        .padding(.top, topInset)
                        .pmToastTransition(edge: .top)
                }
            }
            .animation(.snappy(duration: 0.3), value: finding)
            .onChange(of: showsPrompt, initial: true) { _, shows in presentation.showsCheckPrompt = shows }
            .task(id: CheckKey(songID: song?.id, linesSongID: linesSongID, lineCount: lines.count, mode: modeRawValue)) {
                await check()
            }
            .task(id: finding) {
                // 不理它就自己收起：问的多停一会儿，已经校准好的只是告诉一声。
                guard let shown = finding else { return }
                try? await Task.sleep(for: .seconds(shown.isQuestion ? 15 : 8))
                guard !Task.isCancelled, finding == shown else { return }
                finding = nil
            }
            .sheet(item: $sourcesSong) { song in
                LyricsSourcesView(song: song, editorHasUnsavedChanges: false) { _ in }
            }
    }

    private func check() async {
        guard mode != .off, let song, linesSongID == song.id, !lines.isEmpty,
              !LyricsPlaybackCheckRecords.contains(song.id) else { return }
        try? await Task.sleep(for: Self.settleDelay)
        guard !Task.isCancelled, player.currentSong?.id == song.id, !player.isLiveRadio else { return }
        let store = SpokenWordTranscriptOffsetStore.shared
        // 有声书、播客的文字稿不在这里查。
        guard let key = store.lyricsItemKey(for: song) else { return }
        let timeline = store.unshiftedTimeline(lines, for: song)
        guard timeline.contains(where: \.isSynchronized) else {
            LyricsPlaybackCheckRecords.record(song.id)
            return
        }
        if LyricsPlaybackCheckPolicy.looksMismatched(lines: timeline, songDuration: song.duration) {
            LyricsPlaybackCheckRecords.record(song.id)
            finding = NowPlayingLyricsFinding(songID: song.id, kind: .wrongLyrics)
            return
        }
        // 低电量模式下先不听（不记「查过」，之后再放还会查）。
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        let currentDelay = store.itemDelay(forKey: key) ?? 0
        guard currentDelay == 0, !player.isAppleMusicMode, !song.isStreamDescriptor else {
            LyricsPlaybackCheckRecords.record(song.id)
            return
        }
        let outcome = await LyricsOffsetAutoAligner.align(song: song, lines: timeline, sourceManager: sourceManager)
        guard !Task.isCancelled, player.currentSong?.id == song.id, mode != .off else { return }
        switch outcome {
        case .notCached:
            // 还没缓存到本机：缓存好了再放这首时再查。
            return
        case .inconclusive:
            LyricsPlaybackCheckRecords.record(song.id)
        case .estimate(let delay, let confidence):
            LyricsPlaybackCheckRecords.record(song.id)
            let previous = store.itemDelay(forKey: key) ?? 0
            guard let suggested = LyricsPlaybackCheckPolicy.offsetSuggestion(
                estimatedDelay: delay, confidence: confidence, currentDelay: previous
            ) else { return }
            if mode == .apply {
                store.setItemDelay(suggested, forKey: key)
                finding = NowPlayingLyricsFinding(songID: song.id, kind: .applied(delay: suggested, previous: previous, key: key))
            } else {
                finding = NowPlayingLyricsFinding(songID: song.id, kind: .offset(delay: suggested, key: key))
            }
        }
    }

    private func handle(_ action: NowPlayingLyricsCheckPrompt.Action, finding shown: NowPlayingLyricsFinding) {
        let store = SpokenWordTranscriptOffsetStore.shared
        switch (action, shown.kind) {
        case (.calibrate, .offset(let delay, let key)):
            store.setItemDelay(delay, forKey: key)
        case (.undo, .applied(_, let previous, let key)):
            store.setItemDelay(previous, forKey: key)
        case (.switchLyrics, _):
            if let current = player.currentSong, current.id == shown.songID { sourcesSong = current }
        case (.mute, _):
            modeRawValue = LyricsPlaybackCheckPolicy.Mode.off.rawValue
        default:
            break
        }
        finding = nil
    }
}

/// 查出来的一件事，只对 `songID` 那一首有效（换了歌就不显示）。
struct NowPlayingLyricsFinding: Equatable {
    enum Kind: Equatable {
        /// 整份多半不是这首（或不是这个版本）的。
        case wrongLyrics
        /// 估出来该挪 `delay` 秒，还没挪。
        case offset(delay: TimeInterval, key: String)
        /// 已经直接挪到 `delay`，原来是 `previous`。
        case applied(delay: TimeInterval, previous: TimeInterval, key: String)
    }

    let songID: String
    let kind: Kind

    var isQuestion: Bool {
        if case .applied = kind { return false }
        return true
    }
}

/// 顶上那条提示：一句话、两颗键，下面一行说去哪儿关、给一个「不再提示」。
private struct NowPlayingLyricsCheckPrompt: View {
    enum Action { case calibrate, undo, dismiss, switchLyrics, mute }

    let finding: NowPlayingLyricsFinding
    let onAction: (Action) -> Void

    var body: some View {
        PMToastCapsule(message: message, systemImage: symbol, isCompact: true, accessoryBelow: true) {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    switch finding.kind {
                    case .wrongLyrics:
                        key("lyrics_check_ignore", .dismiss)
                        key("lyrics_check_switch", .switchLyrics, prominent: true)
                    case .offset:
                        key("lyrics_check_ignore", .dismiss)
                        key("lyrics_check_calibrate", .calibrate, prominent: true)
                    case .applied:
                        key("lyrics_check_undo", .undo)
                        key("lyrics_check_ok", .dismiss, prominent: true)
                    }
                }
                HStack(spacing: 6) {
                    Text("lyrics_check_where")
                        .foregroundStyle(.secondary)
                    Button("lyrics_check_mute") { onAction(.mute) }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                        .accessibilityIdentifier("lyricsCheck.mute")
                }
                .font(.caption2)
                .multilineTextAlignment(.center)
            }
        }
        .accessibilityIdentifier("lyricsCheck.prompt")
    }

    private var message: String {
        switch finding.kind {
        case .wrongLyrics:
            return String(localized: "lyrics_check_wrong_lyrics")
        case .offset(let delay, _):
            // 正数是歌词该往后挪：现在的歌词跑在歌声前面。
            let format = delay > 0 ? "lyrics_check_ahead_format" : "lyrics_check_behind_format"
            return String(format: String(localized: String.LocalizationValue(format)), Self.seconds(delay))
        case .applied(let delay, let previous, _):
            let format = delay > previous ? "lyrics_check_applied_later_format" : "lyrics_check_applied_earlier_format"
            return String(format: String(localized: String.LocalizationValue(format)), Self.seconds(delay - previous))
        }
    }

    private var symbol: String {
        if case .wrongLyrics = finding.kind { return "text.badge.xmark" }
        return "waveform.badge.magnifyingglass"
    }

    private static func seconds(_ value: TimeInterval) -> String {
        Duration.milliseconds(Int((abs(value) * 1000).rounded()))
            .formatted(.units(allowed: [.seconds], width: .abbreviated, fractionalPart: .show(length: 1)))
    }

    private func key(_ title: LocalizedStringKey, _ action: Action, prominent: Bool = false) -> some View {
        Button { onAction(action) } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(prominent ? AnyShapeStyle(.tint.opacity(0.22)) : AnyShapeStyle(.primary.opacity(0.08)), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 查过的歌（`LyricsPlaybackCheckLedger`），存在本机，最近 500 首。
@MainActor
enum LyricsPlaybackCheckRecords {
    private static let storageKey = "lyrics.playbackCheck.checkedSongs"
    private static var ledger = LyricsPlaybackCheckLedger(
        songIDs: UserDefaults.standard.stringArray(forKey: storageKey) ?? []
    )

    static func contains(_ songID: String) -> Bool { ledger.contains(songID) }

    static func record(_ songID: String) {
        ledger.record(songID)
        UserDefaults.standard.set(ledger.songIDs, forKey: storageKey)
    }
}
#endif
