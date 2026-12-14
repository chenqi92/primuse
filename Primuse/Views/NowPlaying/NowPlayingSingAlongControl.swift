import PrimuseKit
import SwiftUI

extension NowPlayingControlFace {
    /// 播放页上「伴唱」键的样子:开着或正在跟唱录唱时点亮。
    static func singAlong(isEnabled: Bool) -> NowPlayingControlFace {
        NowPlayingControlFace(
            symbol: KaraokeSingAlongText.symbol,
            label: String(localized: "sing_along_title"),
            isActive: isEnabled,
            isToggle: true
        )
    }
}

/// 轻点开关伴唱并呼出液态玻璃控制卡；长按直接开麦录唱（上滑锁定持续唱，松手出结算卡）。
struct NowPlayingSingAlongControl<Face: View>: View {
    @Environment(AudioPlayerService.self) private var player
    let style: NowPlayingControlStyle
    let dock: SingAlongDockPresentation
    @ViewBuilder let face: (NowPlayingControlFace) -> Face

    private var singAlong: KaraokeSingAlong { .shared }
    private var quickSing: KaraokeQuickSingController { .shared }

    var body: some View {
        let isEnabled = singAlong.isEnabled || quickSing.isCapturingOrStarting
        let availability = KaraokeSingAlong.availability(of: player)
        #if os(iOS)
        face(.singAlong(isEnabled: isEnabled))
            .opacity(availability.keepsOriginalVocal ? 0.4 : 1)
            .frame(width: style.fixedFrame, height: style.fixedFrame)
            .contentShape(Rectangle())
            .modifier(SingAlongHoldToSingGestureModifier(
                isHoldEnabled: !availability.keepsOriginalVocal || availability == .unsupportedSystem || availability == .highFidelityOutput,
                onTap: { tap() },
                onHoldBegan: {
                    dock.dismiss()
                    quickSing.beginHold(for: player, startLocked: false)
                },
                onHoldDrag: { dy in
                    quickSing.updateHoldDrag(translationY: dy)
                },
                onHoldEnded: {
                    let wasBriefHold: Bool = switch quickSing.phase {
                    case .starting(false):
                        true
                    case .singing(false, false):
                        !KaraokeQuickSingPolicy.shouldSettleTake(duration: quickSing.elapsedSeconds)
                    default:
                        false
                    }
                    quickSing.endHold()
                    if wasBriefHold {
                        dock.openMixer(for: player)
                    }
                }
            ))
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(Text("sing_along_title"))
            .accessibilityValue(Self.accessibilityValue(isEnabled: isEnabled, availability: availability))
            .accessibilityHint(Text("sing_along_hold_to_sing_hint"))
            .accessibilityAction { tap() }
            .accessibilityAction(named: Text("sing_along_level_title")) { showMixer() }
            .accessibilityAction(named: Text("sing_along_hold_to_sing")) {
                dock.dismiss()
                quickSing.beginHold(for: player, startLocked: true)
            }
        #else
        Menu {
            Toggle("sing_along_title", isOn: Binding(snapshot: singAlong.isEnabled, set: singAlong.setEnabled))
            Divider()
            ForEach(KaraokeSingAlongPreset.allCases) { preset in
                Button {
                    if !singAlong.isEnabled { singAlong.setEnabled(true) }
                    singAlong.setMix(preset.mix)
                } label: {
                    Text(SingAlongPresetStrip.titleKey(for: preset))
                }
            }
            Divider()
            ForEach(KaraokeSingAlongText.notes(singAlong), id: \.self) { note in Text(verbatim: note) }
        } label: {
            face(.singAlong(isEnabled: isEnabled))
        }
        .frame(width: style.fixedFrame, height: style.fixedFrame)
        #endif
    }

    #if os(iOS)
    private func showMixer() {
        PMHaptics.playbackModeToggled()
        dock.openMixer(for: player)
    }

    private func tap() {
        if quickSing.isCapturingOrStarting {
            PMHaptics.playbackModeToggled()
            quickSing.finish()
            return
        }
        guard singAlong.isEnabled else { showMixer(); return }
        PMHaptics.playbackModeToggled()
        dock.dismiss()
        singAlong.setEnabled(false)
    }
    #endif

    /// 读屏读开关;正在放的东西用不了伴唱时接着读为什么。
    private static func accessibilityValue(isEnabled: Bool, availability: KaraokeSingAlongAvailability) -> Text {
        let state = isEnabled ? String(localized: "a11y_value_on") : String(localized: "a11y_value_off")
        guard availability.keepsOriginalVocal, let reason = KaraokeSingAlongText.message(availability) else {
            return Text(verbatim: state)
        }
        return Text(verbatim: "\(state), \(reason)")
    }
}
