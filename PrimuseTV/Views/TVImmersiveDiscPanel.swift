#if os(tvOS)
import PrimuseKit
import SwiftUI

struct TVImmersiveDiscPanel: View {
    @Binding var discStyle: ImmersiveDiscStyle
    var discPosition: ImmersiveDiscPosition
    var onDismiss: () -> Void
    @AppStorage(ImmersiveVinylStereoPreferences.stereoStorageKey)
    private var stereoEnabled = ImmersiveVinylStereoPreferences.stereoEnabledByDefault
    @AppStorage(VinylPressingStyle.turntableCoverRotatesKey)
    private var rotatesCover = VinylPressingStyle.turntableCoverRotatesByDefault
    private var vinyl = ImmersiveVinylPreferences()
    @FocusState private var focusedDiscAdjustment: DiscAdjustment?

    private enum DiscAdjustment: Hashable {
        case vinyl, compactDisc, stereo, coverRotation, pressingCycle, discFace, left, right, up, down, reset, done
    }

    private func advancePressing() {
        let all = VinylPressingStyle.sharedStyles
        guard let idx = all.firstIndex(of: vinyl.pressing) else { return }
        vinyl.pressing = all[(idx + 1) % all.count]
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                Text("immersive_disc_style").font(.headline).foregroundStyle(.white)
                HStack(spacing: 12) {
                    discAdjustmentButton(.vinyl, title: "immersive_disc_vinyl",
                                         symbol: discStyle == .vinyl ? "checkmark" : "opticaldisc.fill") {
                        discStyle = .vinyl
                    }
                    discAdjustmentButton(.compactDisc, title: "fullscreen_effect_compact_disc",
                                         symbol: discStyle == .compactDisc ? "checkmark" : "opticaldisc") {
                        discStyle = .compactDisc
                    }
                }
                if discStyle == .vinyl {
                    discAdjustmentButton(.stereo, title: "immersive_vinyl_stereo",
                                         symbol: stereoEnabled ? "checkmark.circle.fill" : "cube.transparent") {
                        stereoEnabled.toggle()
                    }
                    discAdjustmentButton(.coverRotation, title: "vinyl_cover_rotates",
                                         symbol: rotatesCover ? "checkmark.circle.fill" : "circle") {
                        rotatesCover.toggle()
                    }
                    .accessibilityIdentifier("playerTurntableCoverRotatesToggle")
                    .accessibilityValue(Text(rotatesCover
                        ? PMString("ext.tv.sources.status.enabled")
                        : PMString("ext.tv.sources.status.disabled")))
                    discAdjustmentButton(.pressingCycle, title: LocalizedStringKey(vinyl.pressing.titleKey),
                                         symbol: vinyl.pressing.symbolName) {
                        advancePressing()
                    }
                    if vinyl.pressing.supportsDiscFace {
                        discAdjustmentButton(.discFace, title: "immersive_vinyl_prefer_disc_face",
                                             symbol: vinyl.prefersDiscFace ? "checkmark.circle.fill" : "circle") {
                            vinyl.prefersDiscFace.toggle()
                        }
                        .accessibilityIdentifier("immersiveVinylPrefersDiscFaceToggle")
                        .accessibilityValue(Text(vinyl.prefersDiscFace
                            ? PMString("ext.tv.sources.status.enabled")
                            : PMString("ext.tv.sources.status.disabled")))
                    }
                }
                Text("immersive_disc_position").font(.headline).foregroundStyle(.white).padding(.top, 6)
                discAdjustmentButton(.left, title: "immersive_disc_move_left", symbol: "arrow.left") {
                    discPosition.move(x: -0.15, y: 0)
                }
                discAdjustmentButton(.right, title: "immersive_disc_move_right", symbol: "arrow.right") {
                    discPosition.move(x: 0.15, y: 0)
                }
                discAdjustmentButton(.up, title: "immersive_disc_move_up", symbol: "arrow.up") {
                    discPosition.move(x: 0, y: -0.15)
                }
                discAdjustmentButton(.down, title: "immersive_disc_move_down", symbol: "arrow.down") {
                    discPosition.move(x: 0, y: 0.15)
                }
                discAdjustmentButton(.reset, title: "reset", symbol: "arrow.counterclockwise") { discPosition.reset() }
                discAdjustmentButton(.done, title: "done", symbol: "checkmark") { onDismiss() }
            }
            .padding(32)
        }
        .frame(width: 440)
        .frame(maxHeight: 820)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        .focusSection()
        .defaultFocus($focusedDiscAdjustment, discStyle == .vinyl ? .vinyl : .compactDisc)
    }

    private func discAdjustmentButton(_ adjustment: DiscAdjustment, title: LocalizedStringKey,
                                      symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
                .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                .tvFocusRing(focusedDiscAdjustment == adjustment, radius: 12, accent: .white, scale: 1.04, lift: 0)
        }
        .buttonStyle(TVBareButtonStyle())
        .focused($focusedDiscAdjustment, equals: adjustment)
        .focusEffectDisabled()
    }
}
#endif
