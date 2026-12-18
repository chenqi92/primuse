#if os(tvOS)
import SwiftUI
import PrimuseKit

/// Apple TV 上的播放时间段编辑页。遥控器拖不了把手:开始、结束各一行,按钮逐秒或
/// 逐五秒挪,正在播的这首还能「设为当前位置」。开关和时间段在最上面一行;挪动时间段
/// 会顺手打开开关,关掉只是暂时整首播放。每一步立刻存下,和 iPhone 一样随即生效。
struct TVPlaybackRangeEditorView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let songID: String
    @State private var draft = SongPlaybackRange(start: 0, end: 0, isEnabled: false)
    @State private var hasStoredRange = false
    @State private var highlightTask: Task<Void, Never>?
    @State private var highlightNotice: String?
    @FocusState private var focusedScrubEdge: SongPlaybackRangePolicy.Edge?
    @State private var scrubResetToken = 0

    private var song: Song? { store.library.song(id: songID) }
    private var songDuration: Double { max(0, song?.duration ?? 0) }
    private var isCurrentSong: Bool { store.nowPlaying.songID == songID }

    var body: some View {
        ZStack {
            TVColor.bg.opacity(0.92).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 8) {
                    TVEyebrow(text: String(localized: "playback_range_title"))
                    Text(song?.title ?? store.nowPlaying.title)
                        .tvFont(.sectionTitle, weight: .bold)
                        .foregroundStyle(TVColor.text)
                        .lineLimit(1)
                }
                if songDuration > 0 {
                    TVSwitchRow(
                        icon: "selection.pin.in.out",
                        title: String(localized: "playback_range_toggle") + " · " + summary,
                        isOn: Binding(
                            get: { draft.isEnabled },
                            set: { draft.isEnabled = $0; commit(enabling: false) }
                        ),
                        maxWidth: 1200
                    )
                    .focusSection()
                    timeline
                    edgeRow(.start)
                    edgeRow(.end)
                    highlightRow
                    HStack(spacing: 22) {
                        if isCurrentSong {
                            TVPillButton(title: String(localized: "playback_range_preview_start"), systemImage: "play.fill") {
                                store.engine.seek(to: draft.start)
                            }
                            TVPillButton(title: String(localized: "playback_range_preview_end"), systemImage: "forward.end.fill") {
                                store.engine.seek(to: max(draft.start, draft.end - 5))
                            }
                        }
                        if hasStoredRange {
                            TVPillButton(title: String(localized: "playback_range_clear"), systemImage: "arrow.uturn.backward") {
                                clear()
                            }
                        }
                        TVPillButton(title: String(localized: "done"), systemImage: "checkmark", style: .solid) {
                            dismiss()
                        }
                    }
                    .focusSection()
                    Text("playback_range_footer")
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("playback_range_unknown_duration")
                        .tvFont(.body)
                        .foregroundStyle(TVColor.textMuted)
                    TVPillButton(title: String(localized: "done"), systemImage: "checkmark", style: .solid) {
                        dismiss()
                    }
                }
            }
            .padding(56)
            .frame(maxWidth: 1300, alignment: .leading)
            .tvPanel(radius: 28)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .onAppear(perform: load)
        .onDisappear { highlightTask?.cancel() }
        .onExitCommand { dismiss() }
    }

    /// 「定位到高潮」:找的时候按钮写着「正在找」,再按一下不重来;没找到在旁边说一句。
    private var highlightRow: some View {
        HStack(spacing: 22) {
            TVPillButton(
                title: highlightTask == nil
                    ? String(localized: "playback_range_highlight")
                    : String(localized: "playback_range_highlight_running"),
                systemImage: "waveform.badge.magnifyingglass"
            ) {
                locateHighlight()
            }
            if let highlightNotice, highlightTask == nil {
                Text(verbatim: highlightNotice)
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                    .lineLimit(2)
            }
        }
        .focusSection()
    }

    private func locateHighlight() {
        guard highlightTask == nil, let song else { return }
        highlightNotice = nil
        var whole = song
        if whole.duration <= 0 { whole.duration = songDuration }
        let target = whole
        let duration = songDuration
        highlightTask = Task {
            let highlight = await store.locatePlaybackRangeHighlight(for: target)
            highlightTask = nil
            guard !Task.isCancelled else { return }
            guard let highlight, let range = AudioClipExportPolicy.range(
                highlightStart: highlight.start,
                highlightEnd: highlight.end,
                songDuration: duration
            ) else {
                highlightNotice = String(localized: "playback_range_highlight_none")
                return
            }
            draft = range
            commit()
        }
    }

    private var summary: String {
        String(
            format: String(localized: "playback_range_summary %@ %@"),
            SongPlaybackRangePolicy.rangeLabel(draft, showsTenths: true),
            SongPlaybackRangePolicy.timeLabel(draft.length, showsTenths: true)
        )
    }

    /// 整首歌的时间轴:选中的一段着色,正在播这首时画出播放头。只看不按。
    private var timeline: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let scale = songDuration > 0 ? width / CGFloat(songDuration) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(TVColor.surfaceStrong).frame(height: 10)
                Capsule()
                    .fill(draft.isEnabled ? TVColor.brand : TVColor.textFaint)
                    .frame(width: max(0, CGFloat(draft.end - draft.start) * scale), height: 10)
                    .offset(x: CGFloat(draft.start) * scale)
                if isCurrentSong {
                    Capsule()
                        .fill(TVColor.text)
                        .frame(width: 4, height: 28)
                        .offset(x: CGFloat(min(max(0, store.currentTime), songDuration)) * scale - 2)
                }
            }
            .frame(height: 28)
        }
        .frame(maxWidth: 1200)
        .frame(height: 28)
        .accessibilityHidden(true)
    }

    /// 一行可聚焦的 0.1s 级精修时间轨（支持方向环 ∓0.1s 步进与遥控触控板连续揉搓 / 外圈旋钮），一行放定长步进按钮。
    private func edgeRow(_ edge: SongPlaybackRangePolicy.Edge) -> some View {
        let value = edge == .start ? draft.start : draft.end
        let title = edge == .start
            ? String(localized: "playback_range_start")
            : String(localized: "playback_range_end")
        return VStack(alignment: .leading, spacing: 12) {
            edgeFineScrubber(edge, title: title, value: value)
            HStack(spacing: 18) {
                TVPillButton(title: String(format: String(localized: "playback_range_minus_seconds %lld"), 5),
                             systemImage: "gobackward.5") { scrubResetToken &+= 1; move(edge, to: value - 5) }
                TVPillButton(title: String(format: String(localized: "playback_range_minus_seconds %lld"), 1),
                             systemImage: "minus") { scrubResetToken &+= 1; move(edge, to: value - 1) }
                TVPillButton(title: String(format: String(localized: "playback_range_plus_seconds %lld"), 1),
                             systemImage: "plus") { scrubResetToken &+= 1; move(edge, to: value + 1) }
                TVPillButton(title: String(format: String(localized: "playback_range_plus_seconds %lld"), 5),
                             systemImage: "goforward.5") { scrubResetToken &+= 1; move(edge, to: value + 5) }
                if isCurrentSong {
                    TVPillButton(title: String(localized: "playback_range_set_to_current"), systemImage: "scope") {
                        scrubResetToken &+= 1
                        move(edge, to: (store.currentTime * 10).rounded() / 10)
                    }
                }
            }
            .focusSection()
        }
    }

    private func edgeFineScrubber(_ edge: SongPlaybackRangePolicy.Edge, title: String, value: Double) -> some View {
        let isFocused = focusedScrubEdge == edge
        let fraction = songDuration > 0 ? min(1, max(0, value / songDuration)) : 0
        return HStack(alignment: .firstTextBaseline, spacing: 18) {
            Text(verbatim: title)
                .tvFont(.rowTitle, weight: .semibold)
                .foregroundStyle(isFocused ? TVColor.text : TVColor.textMuted)
            Text(verbatim: SongPlaybackRangePolicy.timeLabel(value, showsTenths: true))
                .tvFont(.sectionTitle, weight: .bold)
                .monospacedDigit()
                .foregroundStyle(TVColor.text)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(TVColor.text.opacity(isFocused ? 0.28 : 0.14))
                        .frame(height: isFocused ? 6 : 4)
                    Capsule().fill(TVColor.brand)
                        .frame(width: max(0, geo.size.width * fraction), height: isFocused ? 6 : 4)
                }
                .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(width: 240, height: 22)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
        .background(isFocused ? TVColor.surfaceStrong : TVColor.surfaceSubtle, in: Capsule())
        .tvFocusRing(isFocused, capsule: true, scale: 1.03, lift: 0)
        .background {
            TVRemoteScrubPanBridge(
                enabled: isFocused && songDuration > 0,
                currentTime: { edge == .start ? draft.start : draft.end },
                duration: songDuration,
                anchors: isCurrentSong ? [store.currentTime] : [],
                resetToken: scrubResetToken,
                onScrubUpdated: { updated in
                    let quantized = (updated * 10).rounded() / 10
                    let current = edge == .start ? draft.start : draft.end
                    guard abs(quantized - current) >= 0.05 else { return }
                    move(edge, to: quantized)
                }
            )
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        .focusable(true)
        .focused($focusedScrubEdge, equals: edge)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            switch direction {
            case .left:
                scrubResetToken &+= 1
                move(edge, to: ((value - 0.1) * 10).rounded() / 10)
            case .right:
                scrubResetToken &+= 1
                move(edge, to: ((value + 0.1) * 10).rounded() / 10)
            default:
                break
            }
        }
        .onTapGesture {
            if isCurrentSong {
                scrubResetToken &+= 1
                store.engine.seek(to: edge == .start ? draft.start : max(draft.start, draft.end - 5))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: SongPlaybackRangePolicy.timeLabel(value, showsTenths: true)))
        .accessibilityAdjustableAction { direction in
            scrubResetToken &+= 1
            switch direction {
            case .increment: move(edge, to: ((value + 0.1) * 10).rounded() / 10)
            case .decrement: move(edge, to: ((value - 0.1) * 10).rounded() / 10)
            @unknown default: break
            }
        }
        .focusSection()
    }

    private func load() {
        guard let song else { return }
        let stored = SongPlaybackRangeStore.shared.range(for: song)
        draft = stored ?? SongPlaybackRangePolicy.initialRange(songDuration: songDuration)
        hasStoredRange = stored != nil
    }

    private func move(_ edge: SongPlaybackRangePolicy.Edge, to value: Double) {
        draft = SongPlaybackRangePolicy.moving(edge, of: draft, to: value, songDuration: songDuration)
        commit()
    }

    private func commit(enabling: Bool = true) {
        guard let song else { return }
        if enabling { draft.isEnabled = true }
        SongPlaybackRangeStore.shared.setRange(draft, for: song)
        hasStoredRange = true
    }

    private func clear() {
        guard let song else { return }
        SongPlaybackRangeStore.shared.clearRange(for: song)
        draft = SongPlaybackRangePolicy.initialRange(songDuration: songDuration)
        hasStoredRange = false
    }
}
#endif
