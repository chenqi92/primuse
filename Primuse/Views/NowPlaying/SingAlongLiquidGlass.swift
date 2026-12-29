import PrimuseKit
import SwiftUI

// MARK: - Liquid Glass Surface

/// Media-adaptive Liquid Glass surface for Sing-Along floating cards, pills, and singing HUDs.
struct SingAlongLiquidGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var tint: Color = .white
    var isSelected = false
    var isInteractive = true
    var elevated = false

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if !reduceTransparency, #available(iOS 26.0, macOS 26.0, *) {
            if isSelected {
                let effectiveTint: Color = tint == .mint ? .white.opacity(0.28) : tint.opacity(0.26)
                content
                    .glassEffect(.regular.tint(effectiveTint).interactive(isInteractive), in: shape)
                    .contentShape(shape)
            } else {
                content
                    .glassEffect((elevated ? Glass.regular : Glass.clear).interactive(isInteractive), in: shape)
                    .contentShape(shape)
            }
        } else {
            content
                .background {
                    shape.fill(.ultraThinMaterial)
                        .environment(\.colorScheme, .dark)
                    shape.fill(fallbackTint)
                }
                .overlay {
                    shape.strokeBorder(rimGradient, lineWidth: isSelected ? 1.15 : 0.8)
                }
                .shadow(color: .black.opacity(elevated ? 0.28 : 0), radius: elevated ? 14 : 0, y: elevated ? 6 : 0)
                .contentShape(shape)
        }
    }

    private var liquidTint: Color {
        if isSelected { return tint.opacity(0.24) }
        return elevated ? Color(red: 0.08, green: 0.10, blue: 0.14).opacity(0.28) : .white.opacity(0.10)
    }

    private var glassBackingTint: Color {
        if isSelected { return tint.opacity(0.18) }
        return elevated ? Color(red: 0.06, green: 0.07, blue: 0.10).opacity(0.30) : .white.opacity(0.06)
    }

    private var fallbackTint: Color {
        if reduceTransparency {
            return isSelected ? tint.opacity(0.38) : Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.92)
        }
        if isSelected { return tint.opacity(0.24) }
        return elevated ? Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.42) : .white.opacity(0.10)
    }

    private var rimGradient: LinearGradient {
        let top = isSelected ? tint.opacity(0.75) : .white.opacity(elevated ? 0.34 : 0.24)
        let bottom = isSelected ? tint.opacity(0.32) : .white.opacity(0.08)
        return LinearGradient(colors: [top, bottom], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

extension View {
    func singAlongLiquidGlass<S: InsettableShape>(
        _ shape: S,
        tint: Color = .white,
        isSelected: Bool = false,
        isInteractive: Bool = true,
        elevated: Bool = false
    ) -> some View {
        modifier(SingAlongLiquidGlassModifier(
            shape: shape,
            tint: tint,
            isSelected: isSelected,
            isInteractive: isInteractive,
            elevated: elevated
        ))
    }
}

// MARK: - Press-and-Hold + Slide-Up Gesture

#if os(iOS)
/// Distinguishes an immediate tap from a press-and-hold (`>= 320 ms`) while tracking continuous
/// vertical drag for slide-up-to-lock, and guarantees release cleanup on gesture cancellation.
struct SingAlongHoldToSingGestureModifier: ViewModifier {
    let isHoldEnabled: Bool
    let onTap: () -> Void
    let onHoldBegan: () -> Void
    let onHoldDrag: (Double) -> Void
    let onHoldEnded: () -> Void

    @GestureState private var isFingerDown = false
    @State private var touchActive = false
    @State private var holdActivated = false
    @State private var driftedAway = false
    @State private var holdTimerTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($isFingerDown) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        if !touchActive {
                            touchActive = true
                            holdActivated = false
                            driftedAway = false
                            if isHoldEnabled {
                                scheduleHoldTimer()
                            }
                        }
                        if holdActivated {
                            onHoldDrag(Double(value.translation.height))
                        } else {
                            let distance = hypot(value.translation.width, value.translation.height)
                            if distance > KaraokeQuickSingPolicy.maxPreHoldDrift {
                                driftedAway = true
                                holdTimerTask?.cancel()
                                holdTimerTask = nil
                            }
                        }
                    }
                    .onEnded { _ in
                        finishTouch(wasCancelled: false)
                    }
            )
            .onChange(of: isFingerDown) { _, down in
                if !down, touchActive {
                    finishTouch(wasCancelled: true)
                }
            }
            .onDisappear {
                holdTimerTask?.cancel()
                holdTimerTask = nil
            }
    }

    private func scheduleHoldTimer() {
        holdTimerTask?.cancel()
        holdTimerTask = Task { @MainActor in
            try? await Task.sleep(for: KaraokeQuickSingPolicy.holdActivationDelay)
            guard !Task.isCancelled, touchActive, !driftedAway, !holdActivated else { return }
            holdActivated = true
            PMHaptics.playbackModeToggled()
            onHoldBegan()
        }
    }

    private func finishTouch(wasCancelled: Bool) {
        holdTimerTask?.cancel()
        holdTimerTask = nil
        let wasHolding = holdActivated
        let hadDrifted = driftedAway
        touchActive = false
        holdActivated = false
        driftedAway = false
        if wasHolding {
            onHoldEnded()
        } else if !wasCancelled, !hadDrifted {
            onTap()
        }
    }
}
#endif

// MARK: - Horizontal Liquid Glass Fader

struct SingAlongGlassFader: View {
    let title: LocalizedStringKey
    let symbol: String
    let mutedSymbol: String
    let tint: Color
    let value: Double
    let displayedValue: Double
    let isDimmed: Bool
    @Binding var restoreValue: Double
    let onEditing: (Bool) -> Void
    let onChange: (Double) -> Void

    @GestureState private var isDragging = false

    private var percentageText: String {
        displayedValue.formatted(.percent.precision(.fractionLength(0)))
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: toggleMute) {
                Image(systemName: displayedValue <= 0.01 ? mutedSymbol : symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isDimmed ? .white.opacity(0.45) : tint)
                    .frame(width: 28, height: 28)
                    .singAlongLiquidGlass(Circle(), tint: tint, isSelected: !isDimmed && displayedValue > 0.01)
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let fillWidth = max(0, min(width, width * displayedValue))
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(.white.opacity(0.14))
                    Capsule(style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(isDimmed ? 0.28 : 0.72), tint.opacity(isDimmed ? 0.35 : 0.95)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: fillWidth)
                    HStack {
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(isDimmed ? 0.55 : 0.92))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(verbatim: percentageText)
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(.white.opacity(isDimmed ? 0.55 : 0.96))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                }
                .frame(height: 30)
                .clipShape(Capsule(style: .continuous))
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 0.6)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isDragging) { _, state, _ in state = true }
                        .onChanged { drag in
                            let ratio = min(1, max(0, Double(drag.location.x / width)))
                            let rounded = (ratio * 100).rounded() / 100
                            onChange(rounded)
                        }
                )
            }
            .frame(height: 30)
        }
        .onChange(of: isDragging) { _, active in
            onEditing(active)
        }
        .nowPlayingCarouselHorizontalRegion()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: percentageText))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onChange(min(1, max(0, value + 0.05)))
            case .decrement: onChange(min(1, max(0, value - 0.05)))
            @unknown default: break
            }
        }
        .accessibilityAction { toggleMute() }
    }

    private func toggleMute() {
        #if os(iOS)
        PMHaptics.playbackModeToggled()
        #endif
        if value > 0.01 { restoreValue = value }
        onChange(value <= 0.01 ? max(0.15, restoreValue) : 0)
    }
}

// MARK: - Live Singing Liquid Glass HUD

struct SingAlongLiveSingingHUD: View {
    let phase: KaraokeQuickSingController.Phase
    let elapsedSeconds: TimeInterval
    let liveScore: Int?
    let isVoiceDetected: Bool
    let isOnPitch: Bool?
    let onLock: () -> Void
    let onCancel: () -> Void
    let onFinish: () -> Void

    private var indicatorColor: Color {
        if let isOnPitch {
            return isOnPitch ? .mint : .orange
        }
        return isVoiceDetected ? .cyan : .white.opacity(0.65)
    }

    var body: some View {
        Group {
            switch phase {
            case .mixing:
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text("karaoke_mixing")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 18)
                .frame(height: 52)
                .singAlongLiquidGlass(Capsule(style: .continuous), elevated: true)

            case .starting(let isLocked):
                singingBar(isLocked: isLocked, willLockOnRelease: false, isStarting: true)

            case .singing(let isLocked, let willLockOnRelease):
                singingBar(isLocked: isLocked, willLockOnRelease: willLockOnRelease, isStarting: false)

            default:
                EmptyView()
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func singingBar(isLocked: Bool, willLockOnRelease: Bool, isStarting: Bool) -> some View {
        VStack(spacing: 8) {
            if !isLocked {
                HStack(spacing: 5) {
                    Image(systemName: willLockOnRelease ? "lock.fill" : "arrow.up")
                        .font(.caption2.weight(.bold))
                    Text(willLockOnRelease
                         ? LocalizedStringKey("sing_along_release_to_lock")
                         : LocalizedStringKey("sing_along_slide_up_to_lock"))
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(willLockOnRelease ? Color(red: 0.09, green: 0.10, blue: 0.15) : .white.opacity(0.92))
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background {
                    if willLockOnRelease {
                        Capsule(style: .continuous).fill(.white.opacity(0.88))
                    }
                }
                .singAlongLiquidGlass(
                    Capsule(style: .continuous),
                    tint: .white,
                    isSelected: willLockOnRelease,
                    isInteractive: false,
                    elevated: true
                )
            }

            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(indicatorColor.opacity(isVoiceDetected ? 0.30 : 0.16))
                        .frame(width: 36, height: 36)
                        .scaleEffect(isVoiceDetected ? 1.12 : 1.0)
                        .animation(.easeOut(duration: 0.18), value: isVoiceDetected)
                    if isStarting {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(indicatorColor)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(elapsedSeconds.formattedDuration)
                            .font(.system(.subheadline, design: .rounded, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                        if let liveScore {
                            Text(verbatim: "\(liveScore)")
                                .font(.system(.caption, design: .rounded, weight: .heavy).monospacedDigit())
                                .foregroundStyle(.mint)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(.mint.opacity(0.18), in: Capsule())
                        }
                    }
                    if !isLocked {
                        Text("sing_along_release_to_finish")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if isLocked {
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 36, height: 36)
                            .singAlongLiquidGlass(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("cancel"))

                    Button(action: onFinish) {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 13, weight: .bold))
                            Text("karaoke_finish")
                                .font(.footnote.weight(.bold))
                        }
                        .foregroundStyle(Color(red: 0.09, green: 0.10, blue: 0.15))
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .background(.white.opacity(0.88), in: Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("singAlong.quickSing.finish")
                } else {
                    Button(action: onLock) {
                        Image(systemName: "lock.open")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 34, height: 34)
                            .singAlongLiquidGlass(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("sing_along_lock_singing"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: 332)
            .singAlongLiquidGlass(RoundedRectangle(cornerRadius: 24, style: .continuous), elevated: true)
        }
    }
}

// MARK: - Post-Singing Liquid Glass Settlement Card

struct SingAlongTakeReviewCard: View {
    let take: KaraokeQuickSingController.Take
    let isPreviewPlaying: Bool
    let previewProgress: Double
    let onTogglePreview: () -> Void
    let onSingAgain: () -> Void
    let onDelete: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                if let result = take.scoreResult {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(verbatim: "\(result.score)")
                            .font(.system(size: 30, weight: .heavy, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                        Text(verbatim: result.grade.rawValue.uppercased())
                            .font(.system(size: 18, weight: .black, design: .rounded))
                            .foregroundStyle(gradeColor(result.grade))
                    }
                } else {
                    Image(systemName: "waveform.badge.mic")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.mint)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: take.songTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(verbatim: take.duration.formattedDuration)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.66))
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 32, height: 32)
                        .singAlongLiquidGlass(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("karaoke_delete_recording"))

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 32, height: 32)
                        .singAlongLiquidGlass(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("done"))
            }

            Button(action: onTogglePreview) {
                GeometryReader { geo in
                    let fillWidth = max(0, min(geo.size.width, geo.size.width * (isPreviewPlaying ? previewProgress : 0)))
                    ZStack(alignment: .leading) {
                        if isPreviewPlaying {
                            Capsule(style: .continuous)
                                .fill(Color.mint.opacity(0.28))
                                .frame(width: fillWidth)
                        }
                        HStack(spacing: 8) {
                            Image(systemName: isPreviewPlaying ? "stop.fill" : "play.fill")
                                .font(.system(size: 13, weight: .bold))
                            Text(isPreviewPlaying
                                 ? LocalizedStringKey("sing_along_stop_preview")
                                 : LocalizedStringKey("sing_along_preview_take"))
                                .font(.footnote.weight(.semibold))
                            Spacer(minLength: 4)
                            Text(verbatim: take.duration.formattedDuration)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.7))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                    }
                }
                .frame(height: 38)
                .clipShape(Capsule(style: .continuous))
                .singAlongLiquidGlass(Capsule(style: .continuous), tint: .mint, isSelected: isPreviewPlaying)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("singAlong.take.preview")

            HStack(spacing: 8) {
                Button(action: onSingAgain) {
                    Label("sing_along_sing_again", systemImage: "arrow.counterclockwise")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .singAlongLiquidGlass(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("singAlong.take.singAgain")

                ShareLink(item: take.recordingURL) {
                    Label("karaoke_share_recording", systemImage: "square.and.arrow.up")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(Color(red: 0.09, green: 0.10, blue: 0.15))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(.white.opacity(0.88), in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("singAlong.take.share")
            }
        }
        .padding(14)
        .frame(maxWidth: 336)
        .singAlongLiquidGlass(RoundedRectangle(cornerRadius: 26, style: .continuous), elevated: true)
        .environment(\.colorScheme, .dark)
    }

    private func gradeColor(_ grade: KaraokeGrade) -> Color {
        switch grade {
        case .s: .yellow
        case .a: .mint
        case .b: .cyan
        case .c: .orange
        case .d: .gray
        }
    }
}

struct SingAlongQuickSingFailureBanner: View {
    let failure: KaraokeQuickSingController.Failure
    let onEffectsOutput: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.orange)
            Text(verbatim: message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if failure == .effectsOutputRequired {
                Button("karaoke_use_effects_output", action: onEffectsOutput)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color(red: 0.09, green: 0.10, blue: 0.15))
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(.white.opacity(0.88), in: Capsule(style: .continuous))
                    .buttonStyle(.plain)
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 28, height: 28)
                    .singAlongLiquidGlass(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("close"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 336)
        .singAlongLiquidGlass(RoundedRectangle(cornerRadius: 20, style: .continuous), elevated: true)
        .environment(\.colorScheme, .dark)
    }

    private var message: String {
        switch failure {
        case .microphoneDenied:
            String(localized: "karaoke_mic_denied")
        case .microphoneUnavailable:
            String(localized: "karaoke_mic_unavailable")
        case .effectsOutputRequired:
            String(localized: "karaoke_unavailable_high_fidelity")
        case .unavailable(let reason):
            KaraokeSingAlongText.message(reason) ?? String(localized: "karaoke_ai_unsupported_short")
        case .recordingFailed:
            String(localized: "karaoke_recording_failed")
        }
    }
}
