import SwiftUI
import PrimuseKit

/// 播放页「更多」里的「存下到下一首的过渡…」。要不要显示由调用方给的 `request` 决定
/// (`AudioPlayerService.savedTransitionEditorRequest()`:有下一首、两首都是音乐);不读环境,
/// 菜单放在单独的宿主里也能用。
struct SaveTransitionMenuItem: View {
    let request: SavedTransitionEditorRequest?
    let action: (SavedTransitionEditorRequest) -> Void

    var body: some View {
        if let request {
            Button { action(request) } label: {
                Label(String(localized: "saved_transition_menu"), systemImage: SavedTransitionEditor.symbol)
                    .labelStyle(.titleAndIcon)
            }
        }
    }
}

/// 编辑「这一首接下一首」的过渡:A 从哪里开始混、B 从哪里放起、混多长、怎么淡。
///
/// 打开时冻结这一对歌(自然切歌后仍改这一对)。「存储」才写进存档;「试听」把草稿临时交给播放器,
/// 从混合点前几秒放起,只在 A 正在放、B 排在下一首、淡入淡出开着时能用,面板关掉草稿就作废。
/// 淡入淡出关着时照样能存,面板里说一句要打开才会用。
struct SavedTransitionEditor: View {
    nonisolated static let symbol = "arrow.triangle.merge"

    let request: SavedTransitionEditorRequest
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SavedSongTransition
    @State private var hasSaved: Bool

    init(request: SavedTransitionEditorRequest) {
        self.request = request
        let stored = SavedSongTransitionStore.shared.transition(from: request.from, to: request.to)
        _hasSaved = State(initialValue: stored != nil)
        _draft = State(initialValue: Self.fitted(stored ?? Self.suggestion(for: request), to: request))
    }

    /// 没存过时的起点:按设置里的时长,在 A 结尾处混进 B 的开头。
    private static func suggestion(for request: SavedTransitionEditorRequest) -> SavedSongTransition {
        let length = min(max(request.defaultLength, SavedSongTransitionPolicy.shortestBlend), SavedSongTransitionPolicy.longestBlend)
        return SavedSongTransition(
            blendStart: request.outgoing.end - length,
            incomingStart: request.incoming.start,
            blendLength: length,
            curve: .smooth
        )
    }

    /// 按两首这次放得到的那一段夹好再给滑块;放不下时原样给(存的时候播放器到时再夹)。
    private static func fitted(_ transition: SavedSongTransition, to request: SavedTransitionEditorRequest) -> SavedSongTransition {
        SavedSongTransitionPolicy.applied(transition, outgoing: request.outgoing, incoming: request.incoming)?.transition
            ?? SavedSongTransitionPolicy.sanitized(transition)
    }

    private var longestLength: TimeInterval {
        max(SavedSongTransitionPolicy.shortestBlend,
            min(SavedSongTransitionPolicy.longestBlend, request.outgoing.length, request.incoming.length))
    }

    private var blendStartRange: ClosedRange<TimeInterval> {
        request.outgoing.start...max(request.outgoing.start, request.outgoing.end - draft.blendLength)
    }

    private var incomingStartRange: ClosedRange<TimeInterval> {
        request.incoming.start...max(request.incoming.start, request.incoming.end - draft.blendLength)
    }

    private var pairTitle: String { "\(request.from.title) → \(request.to.title)" }

    private var beforeEndText: String {
        let remaining = max(0, request.outgoing.end - draft.blendStart)
        return String(
            format: String(localized: "saved_transition_before_end %@"),
            SongPlaybackRangePolicy.timeLabel(remaining, showsTenths: true)
        )
    }

    private var crossfadeApplies: Bool {
        player.playbackSettings.crossfadeEnabled && player.playbackSettings.outputMode == .effects
    }

    private var canPreview: Bool {
        player.canPreviewSavedTransition(from: request.from, to: request.to)
    }

    var body: some View {
        editorChrome
            .onDisappear { SavedSongTransitionStore.shared.clearPreview() }
    }

    #if os(macOS)
    /// Mac 弹框:标题行写这一对歌,底栏左边删除、右边取消与存储;不套导航栈。
    private var editorChrome: some View {
        VStack(spacing: 0) {
            MacSheetHeader(
                Text("saved_transition_editor_title"),
                subtitle: Text(verbatim: pairTitle),
                systemImage: Self.symbol,
                onClose: { dismiss() }
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    MacSTGroup {
                        MacSTRow(String(localized: "saved_transition_blend_start"), hint: beforeEndText, divider: false, block: true) {
                            blendStartField
                        }
                        MacSTRow(String(localized: "saved_transition_next_start"), block: true) { incomingStartField }
                        MacSTRow(String(localized: "saved_transition_length"), block: true) { lengthField }
                        MacSTRow(String(localized: "saved_transition_curve")) {
                            curvePicker.labelsHidden().frame(width: 180)
                        }
                    }
                    previewRow
                    notes
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            MacSheetFooter {
                if hasSaved {
                    Button(String(localized: "saved_transition_delete"), role: .destructive, action: delete)
                        .buttonStyle(.macSheetDestructive)
                }
            } trailing: {
                Button(String(localized: "cancel")) { dismiss() }
                    .buttonStyle(.macSheet)
                Button(String(localized: "save"), action: save)
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(minWidth: 480, idealWidth: 520, minHeight: 480, idealHeight: 560)
        .background(PMColor.bg)
        .tint(PMColor.brand)
    }
    #else
    private var editorChrome: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: pairTitle)
                        .font(.headline)
                        .lineLimit(3)
                }
                Section {
                    blendStartField
                } header: {
                    Text("saved_transition_blend_start")
                } footer: {
                    Text(verbatim: beforeEndText)
                }
                Section {
                    incomingStartField
                } header: {
                    Text("saved_transition_next_start")
                }
                Section {
                    lengthField
                    curvePicker
                } header: {
                    Text("saved_transition_length")
                }
                Section {
                    previewRow
                } footer: {
                    notes
                }
                if hasSaved {
                    Section {
                        Button(String(localized: "saved_transition_delete"), role: .destructive, action: delete)
                    }
                }
            }
            .navigationTitle(Text("saved_transition_editor_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "save"), action: save)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
    #endif

    // MARK: - Fields

    private var blendStartField: some View {
        // 「用当前位置」只在 A 正在放时有。类型写明:三元式里直接放方法引用,编译器给不出诊断。
        let useCurrent: (() -> Void)? = player.currentSong?.id == request.from.id ? { useCurrentPosition() } : nil
        return SavedTransitionTimeField(
            value: Binding(get: { draft.blendStart }, set: { draft.blendStart = $0 }),
            range: blendStartRange,
            onUseCurrent: useCurrent
        )
    }

    private var incomingStartField: some View {
        SavedTransitionTimeField(
            value: Binding(get: { draft.incomingStart }, set: { draft.incomingStart = $0 }),
            range: incomingStartRange
        )
    }

    private var lengthField: some View {
        HStack(spacing: 12) {
            // 两首里有一首只有半秒长时没得选,只显示时长。
            if longestLength > SavedSongTransitionPolicy.shortestBlend {
                Slider(
                    value: Binding(snapshot: draft.blendLength, set: { setLength($0) }),
                    in: SavedSongTransitionPolicy.shortestBlend...longestLength,
                    step: 0.5
                )
                .accessibilityLabel(Text("saved_transition_length"))
            } else {
                Spacer(minLength: 0)
            }
            Text(verbatim: String(
                format: String(localized: "saved_transition_seconds %@"),
                draft.blendLength.formatted(.number.precision(.fractionLength(1)))
            ))
            .font(.body.monospacedDigit())
            .frame(minWidth: 56, alignment: .trailing)
        }
    }

    private var curvePicker: some View {
        Picker(String(localized: "saved_transition_curve"), selection: $draft.curve) {
            ForEach(SavedTransitionCurve.allCases, id: \.self) { curve in
                Text(Self.title(of: curve)).tag(curve)
            }
        }
    }

    private static func title(of curve: SavedTransitionCurve) -> LocalizedStringKey {
        switch curve {
        case .smooth: "saved_transition_curve_smooth"
        case .linear: "saved_transition_curve_linear"
        case .fadeInOnly: "saved_transition_curve_fade_in_only"
        case .fadeOutOnly: "saved_transition_curve_fade_out_only"
        }
    }

    private var previewRow: some View {
        Button(action: preview) {
            Label(String(localized: "saved_transition_preview"), systemImage: "play.circle")
        }
        .disabled(!canPreview)
    }

    @ViewBuilder
    private var notes: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !crossfadeApplies {
                Text("saved_transition_crossfade_off")
            } else if !player.speedAndPitchCarryOver(from: request.from, to: request.to) {
                Text("song_speed_pitch_transition_note")
            } else if canPreview {
                Text("saved_transition_preview_footer")
            } else {
                Text("saved_transition_preview_unavailable")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Actions

    /// 混合变长时,A 的混合点往前让、B 的起点往前让,两头都还放得下。
    private func setLength(_ length: TimeInterval) {
        draft.blendLength = min(max(length, SavedSongTransitionPolicy.shortestBlend), longestLength)
        draft.blendStart = min(max(draft.blendStart, blendStartRange.lowerBound), blendStartRange.upperBound)
        draft.incomingStart = min(max(draft.incomingStart, incomingStartRange.lowerBound), incomingStartRange.upperBound)
    }

    private func useCurrentPosition() {
        // 十分之一秒够准。
        let position = (player.currentTime * 10).rounded() / 10
        draft.blendStart = min(max(position, blendStartRange.lowerBound), blendStartRange.upperBound)
    }

    private func preview() {
        player.previewSavedTransition(draft, from: request.from, to: request.to)
    }

    private func save() {
        SavedSongTransitionStore.shared.save(draft, from: request.from, to: request.to)
        dismiss()
    }

    private func delete() {
        SavedSongTransitionStore.shared.delete(from: request.from, to: request.to)
        dismiss()
    }
}

/// 一个时间点:减一秒、时间、加一秒,下面一条滑块;A 正在放时多一个「设为当前位置」。
private struct SavedTransitionTimeField: View {
    @Binding var value: TimeInterval
    let range: ClosedRange<TimeInterval>
    var onUseCurrent: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button { move(by: -1) } label: {
                    Image(systemName: "minus").frame(width: 16, height: 16)
                }
                .buttonRepeatBehavior(.enabled)
                .accessibilityLabel(Text("playback_range_nudge_earlier"))
                Text(verbatim: SongPlaybackRangePolicy.timeLabel(value, showsTenths: true))
                    .font(.body.monospacedDigit())
                    .frame(minWidth: 64)
                Button { move(by: 1) } label: {
                    Image(systemName: "plus").frame(width: 16, height: 16)
                }
                .buttonRepeatBehavior(.enabled)
                .accessibilityLabel(Text("playback_range_nudge_later"))
                Spacer(minLength: 4)
                if let onUseCurrent {
                    Button(action: onUseCurrent) {
                        // 窄屏上写不下整句时只留图标。
                        ViewThatFits(in: .horizontal) {
                            Label(String(localized: "playback_range_set_to_current"), systemImage: "scope")
                                .labelStyle(.titleAndIcon)
                                .lineLimit(1)
                                .fixedSize()
                            Image(systemName: "scope")
                        }
                    }
                    .accessibilityLabel(Text("playback_range_set_to_current"))
                }
            }
            .timeFieldButtonStyle()
            if range.upperBound > range.lowerBound {
                Slider(value: Binding(snapshot: clamped(value), set: { value = clamped($0) }), in: range, step: 0.1)
            }
        }
    }

    private func move(by delta: TimeInterval) {
        value = clamped(value + delta)
    }

    private func clamped(_ time: TimeInterval) -> TimeInterval {
        min(max(time, range.lowerBound), range.upperBound)
    }
}

private extension View {
    func timeFieldButtonStyle() -> some View {
        #if os(macOS)
        buttonStyle(.macSheet)
        #else
        buttonStyle(.bordered).controlSize(.small)
        #endif
    }
}
