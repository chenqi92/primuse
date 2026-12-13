import PrimuseKit
import SwiftUI

#if os(iOS)
struct SingAlongMixDock: View {
    let size: CGSize
    let insets: EdgeInsets
    let dock: SingAlongDockPresentation
    let fullscreen: Bool
    @Environment(AudioPlayerService.self) private var player
    private var session: KaraokeSingAlong { .shared }

    var body: some View {
        if dock.expanded || (!fullscreen && session.isEnabled && showsHandle) {
            let action = SingAlongDockPresentation.action(
                enabled: session.isEnabled, model: session.modelStatus,
                availability: KaraokeSingAlong.availability(of: player), phase: session.phase
            )
            SingAlongDockPanel(
                size: size, insets: insets, dock: dock, mix: session.mix, phase: session.phase,
                enabled: session.isEnabled, action: action, change: session.setMix,
                performAction: { perform(action) },
                turnOff: {
                    dock.dismiss()
                    session.setEnabled(false)
                }
            )
            .task(id: dock.expanded) {
                if dock.expanded {
                    _ = await KaraokeSeparationService.shared.checkForModelUpdate()
                }
            }
        }
    }

    private var showsHandle: Bool {
        switch session.menuPhase {
        case .active, .aligning, .preparing, .downloadingModel, .modelFailed, .songFailed: true
        default: false
        }
    }

    private func perform(_ action: SingAlongDockPresentation.Action) {
        switch action {
        case .download, .enable:
            session.setEnabled(true)
        case .retry:
            session.retry()
        case .effectsOutput:
            player.playbackSettings.outputMode = .effects
            dock.openMixer(for: player)
        case .none, .unavailable, .unsupportedSong:
            break
        }
    }
}

struct SingAlongDockPosition {
    let left: CGFloat
    let right: CGFloat
    let top: CGFloat
    let bottom: CGFloat

    init(size: CGSize, insets: EdgeInsets, rtl: Bool) {
        left = (rtl ? insets.trailing : insets.leading) + 23
        right = max(left, size.width - (rtl ? insets.leading : insets.trailing) - 23)
        top = min(size.height / 2, insets.top + 84)
        bottom = max(top, min(size.height - insets.bottom - 84, size.height * 0.68))
    }

    func center(rightSide: Bool, fraction: Double, drag: CGSize) -> CGPoint {
        let x = (rightSide ? right : left) + drag.width
        let y = top + (bottom - top) * fraction + drag.height
        return CGPoint(x: min(right, max(left, x)), y: min(bottom, max(top, y)))
    }

    func snapped(_ point: CGPoint) -> (rightSide: Bool, fraction: Double) {
        (point.x >= (left + right) / 2, min(1, max(0, (point.y - top) / max(1, bottom - top))))
    }
}

struct SingAlongDockPanel: View {
    let size: CGSize
    let insets: EdgeInsets
    let dock: SingAlongDockPresentation
    let mix: KaraokeSingAlongMix
    let phase: KaraokeSingAlongPhase
    let enabled: Bool
    let action: SingAlongDockPresentation.Action
    let change: (KaraokeSingAlongMix) -> Void
    let performAction: () -> Void
    let turnOff: () -> Void

    @AppStorage("singAlongDockRight") private var rightSide = true
    @AppStorage("singAlongDockHeight") private var height = 0.46
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @GestureState private var drag: CGSize?
    @State private var adjusting = false
    @State private var lastTouch = 0

    private var animation: Animation? { reduceMotion ? nil : .snappy(duration: 0.26) }
    private var failed: Bool { KaraokeSingAlongText.canRetry(phase) }
    private var open: Bool { dock.expanded && (drag == nil || !enabled) }
    private var hasFooter: Bool {
        if action != .none { return true }
        switch phase {
        case .preparing, .downloadingModel: return true
        default: return false
        }
    }

    private struct CollapseTimer: Equatable {
        let opening: Int
        let interaction: Int
    }

    private var collapseTimer: CollapseTimer? {
        guard open, enabled, !adjusting, !voiceOver, !switchControl, action == .none else { return nil }
        return .init(opening: dock.opening, interaction: lastTouch)
    }

    var body: some View {
        let rtl = direction == .rightToLeft
        let bounds = SingAlongDockPosition(size: size, insets: insets, rtl: rtl)
        let center = bounds.center(rightSide: rightSide, fraction: height, drag: drag ?? .zero)
        let insideFirst = rightSide != rtl
        let outerRadius: CGFloat = open ? 27 : 22
        let edgeRadius: CGFloat = drag != nil ? outerRadius : (open ? 15 : 10)
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: insideFirst ? outerRadius : edgeRadius,
            bottomLeadingRadius: insideFirst ? outerRadius : edgeRadius,
            bottomTrailingRadius: insideFirst ? edgeRadius : outerRadius,
            topTrailingRadius: insideFirst ? edgeRadius : outerRadius,
            style: .continuous
        )
        let panelWidth = min(236, bounds.right - bounds.left + 46)
        let panelHeight: CGFloat = open ? (hasFooter ? 164 : 122) : 58
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if open && insideFirst { controls }
                VStack(spacing: 0) {
                    handle(bounds)
                    if open && enabled {
                        Button(action: turnOff) {
                            Image(systemName: "power")
                                .font(.system(size: 16, weight: .semibold))
                                .frame(width: 32, height: 32)
                                .background(.white.opacity(0.1), in: Circle())
                                .frame(width: 46, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("singAlong.mix.off")
                        .accessibilityLabel(Text(verbatim: String(localized: "sing_along_title") + " · " + String(localized: "close")))
                    }
                }
                .overlay(alignment: insideFirst ? .leading : .trailing) {
                    if open {
                        Capsule().fill(.white.opacity(0.14)).frame(width: 1, height: 72)
                    }
                }
                if open && !insideFirst { controls }
            }
            .frame(height: open ? (hasFooter ? 110 : 122) : 58)
            if open && hasFooter { footer }
        }
        .frame(width: open ? panelWidth : 46, height: panelHeight)
        .background {
            shape.fill(.thinMaterial)
                .overlay { shape.fill(Color.black.opacity(opaque ? 0.92 : 0.46)) }
                .overlay { shape.strokeBorder(.white.opacity(0.19), lineWidth: 0.8) }
                .shadow(color: .black.opacity(0.22), radius: 9, y: 3)
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .position(
            x: open ? (rightSide ? bounds.right - (panelWidth - 46) / 2 : bounds.left + (panelWidth - 46) / 2) : center.x,
            y: center.y
        )
        .animation(drag == nil ? animation : nil, value: drag == nil)
        .animation(drag == nil ? animation : nil, value: rightSide)
        .animation(drag == nil ? animation : nil, value: height)
        .onChange(of: adjusting) { _, _ in lastTouch += 1 }
        .onChange(of: mix) { _, _ in if !adjusting { lastTouch += 1 } }
        .task(id: collapseTimer) {
            guard collapseTimer != nil else { return }
            do { try await Task.sleep(for: .seconds(7)) } catch { return }
            guard !Task.isCancelled, collapseTimer != nil else { return }
            withAnimation(animation) { dock.dismiss() }
        }
    }

    private var controls: some View {
        SingAlongMixDials(mix: mix, onChange: change, onEditing: { adjusting = $0 })
            .padding(.leading, rightSide == (direction == .leftToRight) ? 10 : 0)
            .padding(.trailing, rightSide == (direction == .leftToRight) ? 0 : 10)
    }

    @ViewBuilder private var footer: some View {
        Group {
            switch action {
            case .download:
                let size = ByteCountFormatter.string(fromByteCount: KaraokeVocalModel.approximateDownloadBytes, countStyle: .file)
                footerButton(String(format: String(localized: "karaoke_ai_download_format"), size), "arrow.down.circle")
            case .enable:
                footerButton(String(localized: "enable"), "power")
            case .effectsOutput:
                footerButton(String(localized: "karaoke_use_effects_output"), "speaker.wave.2")
            case .retry:
                footerButton(String(localized: "karaoke_ai_retry"), "arrow.clockwise")
            case .unavailable(let reason):
                Text(verbatim: KaraokeSingAlongText.unavailableReason(.unavailable(reason)) ?? String(localized: "karaoke_ai_unsupported_short"))
            case .unsupportedSong:
                Text("karaoke_ai_unsupported_short")
            case .none:
                if KaraokeSeparationService.shared.modelState == .ready && KaraokeSeparationService.shared.hasModelUpdate {
                    Button {
                        KaraokeSeparationService.shared.updateModel()
                    } label: {
                        Label(String(localized: "karaoke_ai_update_model"), systemImage: "arrow.triangle.2.circlepath")
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(.white.opacity(0.12), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(verbatim: KaraokeSingAlongText.summary(phase, mix: mix, showsProgress: true))
                        .monospacedDigit()
                }
            }
        }
        .font(.footnote.weight(.medium))
        .multilineTextAlignment(.center)
        .lineLimit(2)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func footerButton(_ title: String, _ symbol: String) -> some View {
        Button(action: performAction) {
            Label(title, systemImage: symbol)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(.white.opacity(0.12), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("singAlong.mix.action")
    }

    private func handle(_ bounds: SingAlongDockPosition) -> some View {
        ZStack {
            if !open || progress < 1 {
                Circle().stroke(.white.opacity(0.16), lineWidth: 2)
                Circle().trim(from: 0, to: progress)
                    .stroke(failed ? Color.orange : Color.mint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            if open {
                Image(systemName: enabled ? (rightSide ? "chevron.right" : "chevron.left") : "xmark")
                    .font(.system(size: 15, weight: .bold))
            } else {
                Image(systemName: failed ? "exclamationmark" : "waveform")
                    .font(.system(size: 15, weight: .semibold))
            }
        }
        .frame(width: 32, height: 32)
        .frame(width: 46, height: open ? 44 : 58)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .global)
                .updating($drag) { value, state, _ in state = value.translation }
                .onEnded { value in
                    let point = bounds.center(rightSide: rightSide, fraction: height, drag: value.translation)
                    let snap = bounds.snapped(point)
                    if enabled { dock.dismiss() }
                    rightSide = snap.rightSide
                    height = snap.fraction
                    PMHaptics.albumFlowDetent()
                }
                .exclusively(before: TapGesture().onEnded { toggle() })
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("sing_along_title"))
        .accessibilityValue(Text(verbatim: KaraokeSingAlongText.summary(phase, mix: mix, showsProgress: true)))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle() }
        .accessibilityIdentifier("singAlong.mix.handle")
    }

    private var progress: CGFloat {
        switch phase {
        case .preparing(let amount, _): amount ?? 0
        case .downloadingModel(let amount): amount
        default: 1
        }
    }

    private func toggle() {
        PMHaptics.playbackModeToggled()
        withAnimation(animation) {
            if dock.expanded { dock.dismiss() } else { dock.present() }
        }
        lastTouch += 1
    }
}
#endif

struct SingAlongMixDials: View {
    let mix: KaraokeSingAlongMix
    let onChange: (KaraokeSingAlongMix) -> Void
    var onEditing: (Bool) -> Void = { _ in }
    @AppStorage("singAlongRestoreVocal") private var restoreVocal = 1.0
    @AppStorage("singAlongRestoreBacking") private var restoreBacking = 1.0

    var body: some View {
        HStack(spacing: 4) {
            SingAlongGainDial(title: "karaoke_vocals", symbol: "waveform", tint: .mint, value: mix.vocal,
                              restore: $restoreVocal, editing: onEditing) { onChange(.init(vocal: $0, backing: mix.backing)) }
            SingAlongGainDial(title: "karaoke_export_part_instrumental", symbol: "music.note", tint: .orange,
                              value: mix.backing, restore: $restoreBacking, editing: onEditing) {
                onChange(.init(vocal: mix.vocal, backing: $0))
            }
        }
    }
}

private struct SingAlongGainDial: View {
    let title: LocalizedStringKey
    let symbol: String
    let tint: Color
    let value: Double
    @Binding var restore: Double
    let editing: (Bool) -> Void
    let change: (Double) -> Void

    @State private var start: Double?
    @State private var vertical = true
    @GestureState private var dragging = false
    @Environment(\.colorScheme) private var scheme

    private var percentage: String { value.formatted(.percent.precision(.fractionLength(0))) }

    var body: some View {
        VStack(spacing: 1) {
            ZStack {
                Circle().trim(from: 0, to: 0.75)
                    .stroke(.primary.opacity(0.16), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(135))
                Circle().trim(from: 0, to: 0.75 * value)
                    .stroke(tint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(135))
                Circle().fill(.primary).frame(width: 7, height: 7)
                    .offset(y: -31)
                    .rotationEffect(.degrees(225 + 270 * value))
                Text(verbatim: percentage)
                    .font(.system(.subheadline, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .frame(width: 48)
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(scheme == .dark ? tint : .primary)
                    .offset(y: 24)
            }
            .frame(width: 62, height: 62)
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.68)
                .frame(height: 31, alignment: .center)
        }
        .frame(maxWidth: 92)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { gesture in
                    let delta = gesture.translation
                    if start == nil {
                        start = value
                        vertical = abs(delta.height) >= abs(delta.width)
                    }
                    let movement = vertical ? -delta.height : delta.width
                    change(KaraokeSingAlongMix.adjustedGain(from: start ?? value, drag: movement))
                }
                .exclusively(before: TapGesture().onEnded { toggleMute() })
        )
        .onChange(of: dragging) { _, active in
            if !active { start = nil }
            editing(active)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: percentage))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: adjust(0.05)
            case .decrement: adjust(-0.05)
            @unknown default: break
            }
        }
        .accessibilityAction { toggleMute() }
        #if os(macOS)
        .focusable()
        .onKeyPress(.upArrow) { adjust(0.05); return .handled }
        .onKeyPress(.downArrow) { adjust(-0.05); return .handled }
        .onKeyPress(.space) { toggleMute(); return .handled }
        #endif
    }

    private func adjust(_ amount: Double) {
        change(min(1, max(0, value + amount)))
    }

    private func toggleMute() {
        #if os(iOS)
        PMHaptics.playbackModeToggled()
        #endif
        if value > 0 { restore = value }
        change(value == 0 ? restore : 0)
    }
}
