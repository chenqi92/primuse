import PrimuseKit
import SwiftUI

#if os(iOS)
struct SingAlongMixDock: View {
    let size: CGSize
    let insets: EdgeInsets
    let dock: SingAlongDockPresentation
    let fullscreen: Bool
    var onOpenStage: (() -> Void)? = nil

    @Environment(AudioPlayerService.self) private var player
    private var session: KaraokeSingAlong { .shared }
    private var quickSing: KaraokeQuickSingController { .shared }

    var body: some View {
        if quickSing.isOverlayVisible {
            quickSingOverlay
        } else if dock.expanded || (!fullscreen && session.isEnabled && showsHandle) {
            let action = SingAlongDockPresentation.action(
                enabled: session.isEnabled,
                model: session.modelStatus,
                availability: KaraokeSingAlong.availability(of: player),
                phase: session.phase
            )
            SingAlongDockPanel(
                size: size,
                insets: insets,
                dock: dock,
                mix: session.mix,
                phase: session.phase,
                enabled: session.isEnabled,
                action: action,
                hasModelUpdate: KaraokeSeparationService.shared.modelState == .ready
                    && KaraokeSeparationService.shared.hasModelUpdate,
                pitchSemitones: displayedPitchSemitones,
                canAdjustPitch: canAdjustPitch,
                change: { newMix in
                    enableOnInteractionIfPossible(action: action)
                    session.setMix(newMix)
                },
                performAction: { perform(action) },
                turnOff: {
                    dock.dismiss()
                    session.setEnabled(false)
                },
                onUpdateModel: {
                    KaraokeSeparationService.shared.updateModel()
                },
                onStepPitch: { delta in
                    stepPitch(by: delta)
                },
                onResetPitch: {
                    resetPitch()
                },
                onOpenStage: onOpenStage.map { openStage in
                    {
                        dock.dismiss()
                        openStage()
                    }
                },
                onTapQuickSing: {
                    dock.dismiss()
                    quickSing.beginHold(for: player, startLocked: true)
                },
                onHoldQuickSingBegan: {
                    dock.dismiss()
                    quickSing.beginHold(for: player, startLocked: false)
                },
                onHoldQuickSingDrag: { dy in
                    quickSing.updateHoldDrag(translationY: dy)
                },
                onHoldQuickSingEnded: {
                    quickSing.endHold()
                }
            )
            .task(id: dock.expanded) {
                if dock.expanded {
                    _ = await KaraokeSeparationService.shared.checkForModelUpdate()
                }
            }
        }
    }

    @ViewBuilder
    private var quickSingOverlay: some View {
        let bottomPad = max(insets.bottom + 96, 102)
        ZStack(alignment: .bottom) {
            Color.clear
            Group {
                switch quickSing.phase {
                case .starting, .singing, .mixing:
                    SingAlongLiveSingingHUD(
                        phase: quickSing.phase,
                        elapsedSeconds: quickSing.elapsedSeconds,
                        liveScore: quickSing.liveScore,
                        isVoiceDetected: quickSing.isVoiceDetected,
                        isOnPitch: quickSing.isOnPitch,
                        onLock: { quickSing.lockSinging() },
                        onCancel: { quickSing.cancel() },
                        onFinish: { quickSing.finish() }
                    )
                case .reviewing(let take):
                    SingAlongTakeReviewCard(
                        take: take,
                        isPreviewPlaying: quickSing.isPreviewPlaying,
                        previewProgress: quickSing.previewProgress,
                        onTogglePreview: { quickSing.togglePreview(for: player) },
                        onSingAgain: { quickSing.singAgain(for: player) },
                        onDelete: { quickSing.dismissReview(deletingRecording: true) },
                        onDismiss: { quickSing.dismissReview(deletingRecording: false) }
                    )
                case .failed(let failure):
                    SingAlongQuickSingFailureBanner(
                        failure: failure,
                        onEffectsOutput: { quickSing.switchToEffectsAndRetry(for: player) },
                        onDismiss: { quickSing.cancel() }
                    )
                case .idle:
                    EmptyView()
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, bottomPad)
        }
        .frame(width: size.width, height: size.height)
    }

    private var showsHandle: Bool {
        switch session.menuPhase {
        case .active, .aligning, .preparing, .downloadingModel, .modelFailed, .songFailed: true
        default: false
        }
    }

    private var canAdjustPitch: Bool {
        PlaybackPitchPolicy.availability(
            isSpokenWord: player.currentItemIsSpokenWord,
            isLiveRadio: player.isLiveRadio,
            isAppleMusic: player.isAppleMusicMode,
            isCasting: player.castingRenderer != nil,
            isHighFidelityOutput: player.outputMode(for: player.currentSong) == .highFidelity
        ) == .available
    }

    private var isVarispeedPitch: Bool {
        !player.currentItemIsSpokenWord && player.playbackSettings.speedPitchMode == .varispeed
    }

    private var displayedPitchSemitones: Int {
        if isVarispeedPitch {
            return Int(VarispeedPolicy.semitones(forRate: player.playbackSettings.varispeedRate).rounded())
        }
        return player.playbackSettings.pitchSemitones
    }

    private func stepPitch(by delta: Int) {
        guard canAdjustPitch else { return }
        PMHaptics.playbackModeToggled()
        if isVarispeedPitch {
            let next = min(VarispeedPolicy.semitoneRange.upperBound,
                           max(VarispeedPolicy.semitoneRange.lowerBound, displayedPitchSemitones + delta))
            player.playbackSettings.setVarispeed(semitones: next)
        } else {
            let next = min(PlaybackPitchPolicy.range.upperBound,
                           max(PlaybackPitchPolicy.range.lowerBound, player.playbackSettings.pitchSemitones + delta))
            player.playbackSettings.pitchSemitones = next
        }
    }

    private func resetPitch() {
        guard canAdjustPitch, displayedPitchSemitones != 0 else { return }
        PMHaptics.playbackModeToggled()
        if isVarispeedPitch {
            player.playbackSettings.resetVarispeed()
        } else {
            player.playbackSettings.pitchSemitones = 0
        }
    }

    private func enableOnInteractionIfPossible(action: SingAlongDockPresentation.Action) {
        guard !session.isEnabled else { return }
        switch action {
        case .enable, .download:
            session.setEnabled(true)
        case .effectsOutput:
            player.playbackSettings.outputMode = .effects
            session.setEnabled(true)
        case .none, .retry, .unavailable, .unsupportedSong:
            break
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
    var hasModelUpdate = false
    var pitchSemitones = 0
    var canAdjustPitch = true
    let change: (KaraokeSingAlongMix) -> Void
    let performAction: () -> Void
    let turnOff: () -> Void
    var onUpdateModel: (() -> Void)? = nil
    var onStepPitch: ((Int) -> Void)? = nil
    var onResetPitch: (() -> Void)? = nil
    var onOpenStage: (() -> Void)? = nil
    var onTapQuickSing: (() -> Void)? = nil
    var onHoldQuickSingBegan: (() -> Void)? = nil
    var onHoldQuickSingDrag: ((Double) -> Void)? = nil
    var onHoldQuickSingEnded: (() -> Void)? = nil

    @AppStorage("singAlongDockRight") private var rightSide = true
    @AppStorage("singAlongDockHeight") private var height = 0.46
    @AppStorage("singAlongRestoreVocal") private var restoreVocal = 1.0
    @AppStorage("singAlongRestoreBacking") private var restoreBacking = 1.0
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @GestureState private var drag: CGSize?
    @State private var adjusting = false
    @State private var lastTouch = 0

    private var animation: Animation? { reduceMotion ? nil : .snappy(duration: 0.28) }
    private var failed: Bool { KaraokeSingAlongText.canRetry(phase) }
    private var open: Bool { dock.expanded && (drag == nil || !enabled) }

    /// Whether Sing-Along is actually reducing vocals right now (as opposed to disabled or blocked).
    private var isMixEffective: Bool {
        guard enabled else { return false }
        if case .unavailable = phase { return false }
        return true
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
        Group {
            if open {
                expandedFloatingCard
            } else {
                collapsedEdgeOrb(bounds: bounds, rtl: rtl)
            }
        }
        .onChange(of: adjusting) { _, _ in lastTouch += 1 }
        .onChange(of: mix) { _, _ in if !adjusting { lastTouch += 1 } }
        .task(id: collapseTimer) {
            guard collapseTimer != nil else { return }
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard !Task.isCancelled, collapseTimer != nil else { return }
            withAnimation(animation) { dock.dismiss() }
        }
    }

    // MARK: - Collapsed Liquid Glass Edge Orb

    private func collapsedEdgeOrb(bounds: SingAlongDockPosition, rtl: Bool) -> some View {
        let center = bounds.center(rightSide: rightSide, fraction: height, drag: drag ?? .zero)
        let insideFirst = rightSide != rtl
        let outerRadius: CGFloat = 22
        let edgeRadius: CGFloat = drag != nil ? outerRadius : 11
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: insideFirst ? outerRadius : edgeRadius,
            bottomLeadingRadius: insideFirst ? outerRadius : edgeRadius,
            bottomTrailingRadius: insideFirst ? edgeRadius : outerRadius,
            topTrailingRadius: insideFirst ? edgeRadius : outerRadius,
            style: .continuous
        )

        return ZStack {
            Circle()
                .stroke(.white.opacity(0.16), lineWidth: 2)
                .frame(width: 32, height: 32)
            if progress < 1 || failed {
                Circle()
                    .trim(from: 0, to: max(0.08, progress))
                    .stroke(failed ? Color.orange : Color.mint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 32, height: 32)
            }
            Image(systemName: failed ? "exclamationmark" : "waveform")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(failed ? Color.orange : Color.mint)
        }
        .frame(width: 46, height: 54)
        .singAlongLiquidGlass(shape, tint: .mint, elevated: true)
        .environment(\.colorScheme, .dark)
        .gesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .global)
                .updating($drag) { value, state, _ in state = value.translation }
                .onEnded { value in
                    let point = bounds.center(rightSide: rightSide, fraction: height, drag: value.translation)
                    let snap = bounds.snapped(point)
                    rightSide = snap.rightSide
                    height = snap.fraction
                    PMHaptics.albumFlowDetent()
                }
                .exclusively(before: TapGesture().onEnded { toggle() })
        )
        .position(x: center.x, y: center.y)
        .animation(drag == nil ? animation : nil, value: drag == nil)
        .animation(drag == nil ? animation : nil, value: rightSide)
        .animation(drag == nil ? animation : nil, value: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("sing_along_title"))
        .accessibilityValue(Text(verbatim: KaraokeSingAlongText.summary(phase, mix: mix, showsProgress: true)))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle() }
        .accessibilityIdentifier("singAlong.mix.handle")
    }

    // MARK: - Expanded Liquid Glass Control Card

    private var expandedFloatingCard: some View {
        let cardWidth = min(344, max(268, size.width - insets.leading - insets.trailing - 24))
        let bottomClearance = max(insets.bottom + 96, 102)
        let cardShape = RoundedRectangle(cornerRadius: 26, style: .continuous)

        return ZStack(alignment: .bottom) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(animation) { dock.dismiss() }
                }
                .accessibilityHidden(true)

            VStack(spacing: 10) {
                headerRow
                presetAndKeyRow
                fadersSection
                bottomActionRow
            }
            .padding(13)
            .frame(width: cardWidth)
            .singAlongLiquidGlass(cardShape, elevated: true)
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .padding(.bottom, bottomClearance)
        }
        .frame(width: size.width, height: size.height)
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Button {
                touch()
                if enabled {
                    turnOff()
                } else {
                    performAction()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: enabled ? "power" : KaraokeSingAlongText.symbol)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(enabled ? Color.mint : .white.opacity(0.82))
                    Text("sing_along_title")
                        .font(.subheadline.weight(.bold))
                        .lineLimit(1)
                    if let badge = statusBadgeText {
                        Text(verbatim: badge)
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(failed ? Color.orange : Color.mint)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 11)
                .frame(height: 32)
                .singAlongLiquidGlass(Capsule(style: .continuous), tint: .mint, isSelected: enabled)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(enabled ? "singAlong.mix.off" : "singAlong.mix.toggle")
            .accessibilityLabel(Text(verbatim: String(localized: "sing_along_title") + (enabled ? " · " + String(localized: "close") : "")))

            Spacer(minLength: 4)

            if let onOpenStage {
                Button {
                    PMHaptics.playbackModeToggled()
                    onOpenStage()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "music.mic")
                            .font(.system(size: 12, weight: .semibold))
                        Text("sing_along_enter_stage")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .singAlongLiquidGlass(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("singAlong.mix.stage")
            }

            Button(action: toggle) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 32, height: 32)
                    .singAlongLiquidGlass(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("close"))
            .accessibilityIdentifier("singAlong.mix.handle")
        }
    }

    private var presetAndKeyRow: some View {
        HStack(spacing: 6) {
            SingAlongPresetStrip(
                mix: mix,
                isEffective: isMixEffective,
                onSelect: { preset in
                    PMHaptics.playbackModeToggled()
                    touch()
                    change(preset.mix)
                }
            )

            if onStepPitch != nil, canAdjustPitch {
                keyShiftCapsule
            }
        }
    }

    private var keyShiftCapsule: some View {
        let keyText = pitchSemitones == 0
            ? String(localized: "karaoke_key_original")
            : String(format: "%+d", pitchSemitones)

        return HStack(spacing: 0) {
            Button {
                touch()
                onStepPitch?(-1)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 26, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(pitchSemitones <= PlaybackPitchPolicy.range.lowerBound)
            .accessibilityLabel(Text("karaoke_key_down"))

            Button {
                touch()
                onResetPitch?()
            } label: {
                Text(verbatim: keyText)
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(pitchSemitones == 0 ? .white.opacity(0.86) : Color.mint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(minWidth: 32, minHeight: 30)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("karaoke_key"))
            .accessibilityValue(Text(verbatim: keyText))

            Button {
                touch()
                onStepPitch?(1)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 26, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(pitchSemitones >= PlaybackPitchPolicy.range.upperBound)
            .accessibilityLabel(Text("karaoke_key_up"))
        }
        .singAlongLiquidGlass(Capsule(style: .continuous), tint: .mint, isSelected: pitchSemitones != 0)
    }

    private var fadersSection: some View {
        VStack(spacing: 7) {
            SingAlongGlassFader(
                title: "karaoke_vocals",
                symbol: "person.wave.2.fill",
                mutedSymbol: "person.slash.fill",
                tint: .mint,
                value: mix.vocal,
                displayedValue: isMixEffective ? mix.vocal : 1.0,
                isDimmed: !isMixEffective,
                restoreValue: $restoreVocal,
                onEditing: { adjusting = $0 }
            ) { newVocal in
                change(.init(vocal: newVocal, backing: mix.backing))
            }

            SingAlongGlassFader(
                title: "karaoke_export_part_instrumental",
                symbol: "music.note",
                mutedSymbol: "speaker.slash.fill",
                tint: .cyan,
                value: mix.backing,
                displayedValue: isMixEffective ? mix.backing : 1.0,
                isDimmed: !isMixEffective,
                restoreValue: $restoreBacking,
                onEditing: { adjusting = $0 }
            ) { newBacking in
                change(.init(vocal: mix.vocal, backing: newBacking))
            }
        }
    }

    @ViewBuilder
    private var bottomActionRow: some View {
        VStack(spacing: 7) {
            switch action {
            case .download:
                let bytes = ByteCountFormatter.string(fromByteCount: KaraokeSeparationService.shared.modelDownloadBytes, countStyle: .file)
                contextualActionButton(
                    title: String(format: String(localized: "karaoke_ai_download_format"), bytes),
                    symbol: "arrow.down.circle.fill",
                    prominent: true
                )
            case .enable:
                contextualActionButton(
                    title: String(localized: "enable"),
                    symbol: "power",
                    prominent: true
                )
            case .effectsOutput:
                contextualActionButton(
                    title: String(localized: "karaoke_use_effects_output"),
                    symbol: "speaker.wave.2.fill",
                    prominent: true
                )
            case .retry:
                contextualActionButton(
                    title: String(localized: "karaoke_ai_retry"),
                    symbol: "arrow.clockwise",
                    prominent: false
                )
            case .unavailable(let reason):
                Text(verbatim: KaraokeSingAlongText.unavailableReason(.unavailable(reason))
                    ?? String(localized: "karaoke_ai_unsupported_short"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            case .unsupportedSong:
                Text("karaoke_ai_unsupported_short")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.75))
            case .none:
                if hasModelUpdate, let onUpdateModel {
                    Button(action: onUpdateModel) {
                        Label("karaoke_ai_update_model", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .singAlongLiquidGlass(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            if showsQuickSingButton {
                quickSingHoldCapsule
            }
        }
    }

    private var showsQuickSingButton: Bool {
        guard onTapQuickSing != nil || onHoldQuickSingBegan != nil else { return false }
        if case .unavailable(let reason) = action, reason != .unsupportedSystem {
            return false
        }
        return true
    }

    private var quickSingHoldCapsule: some View {
        HStack(spacing: 7) {
            Image(systemName: "mic.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.mint)
            Text("sing_along_hold_to_sing")
                .font(.footnote.weight(.bold))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 38)
        .singAlongLiquidGlass(Capsule(style: .continuous), tint: .mint, isSelected: true)
        .modifier(SingAlongHoldToSingGestureModifier(
            isHoldEnabled: onHoldQuickSingBegan != nil,
            onTap: { onTapQuickSing?() },
            onHoldBegan: { onHoldQuickSingBegan?() },
            onHoldDrag: { onHoldQuickSingDrag?($0) },
            onHoldEnded: { onHoldQuickSingEnded?() }
        ))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text("sing_along_hold_to_sing"))
        .accessibilityAction { onTapQuickSing?() }
        .accessibilityIdentifier("singAlong.quickSing.hold")
    }

    private func contextualActionButton(title: String, symbol: String, prominent: Bool) -> some View {
        Button {
            touch()
            performAction()
        } label: {
            Label(title, systemImage: symbol)
                .font(.footnote.weight(.bold))
                .foregroundStyle(prominent ? Color.black : .white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background {
                    if prominent {
                        Capsule(style: .continuous).fill(Color.mint)
                    }
                }
                .singAlongLiquidGlass(
                    Capsule(style: .continuous),
                    tint: .mint,
                    isSelected: prominent
                )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("singAlong.mix.action")
    }

    private var statusBadgeText: String? {
        guard enabled else { return nil }
        switch phase {
        case .active:
            return "AI"
        case .preparing(let amount, let hold):
            if hold == .cooling { return String(localized: "karaoke_ai_cooling") }
            if let amount, amount < 1 {
                return amount.formatted(.percent.precision(.fractionLength(0)))
            }
            return nil
        case .downloadingModel(let amount):
            return amount.formatted(.percent.precision(.fractionLength(0)))
        case .modelFailed, .songFailed:
            return "!"
        default:
            return nil
        }
    }

    private var progress: CGFloat {
        switch phase {
        case .preparing(let amount, _): amount ?? 0
        case .downloadingModel(let amount): amount
        default: 1
        }
    }

    private func touch() {
        lastTouch += 1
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

// MARK: - Shared Quick Presets & Dials (iOS & macOS)

struct SingAlongPresetStrip: View {
    let mix: KaraokeSingAlongMix
    var isEffective = true
    let onSelect: (KaraokeSingAlongPreset) -> Void

    var body: some View {
        let activePreset = isEffective ? KaraokeSingAlongPreset.matching(mix) : .original
        HStack(spacing: 4) {
            ForEach(KaraokeSingAlongPreset.allCases) { preset in
                let selected = activePreset == preset
                Button {
                    onSelect(preset)
                } label: {
                    Text(Self.titleKey(for: preset))
                        .font(.caption.weight(selected ? .bold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                        .foregroundStyle(selected ? Color.mint : .primary.opacity(0.82))
                        .padding(.horizontal, 9)
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .singAlongLiquidGlass(
                            Capsule(style: .continuous),
                            tint: .mint,
                            isSelected: selected
                        )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    static func titleKey(for preset: KaraokeSingAlongPreset) -> LocalizedStringKey {
        switch preset {
        case .instrumental: "sing_along_level_instrumental"
        case .guide: "sing_along_preset_guide"
        case .original: "sing_along_preset_original"
        }
    }
}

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
