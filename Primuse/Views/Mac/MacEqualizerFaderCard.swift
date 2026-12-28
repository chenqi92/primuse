#if os(macOS)
import SwiftUI

struct MacEQFaderCard: View {
    let bands: [String]
    let headroomLoweredDB: Float?
    @Binding var bypassAntiClipping: Bool
    @Binding var gains: [Int]

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(Array(bands.enumerated()), id: \.offset) { index, band in
                    MacEQFader(
                        band: band,
                        gain: Binding(
                            get: { gains.indices.contains(index) ? gains[index] : 0 },
                            set: { newValue in
                                guard gains.indices.contains(index) else { return }
                                gains[index] = max(-12, min(12, newValue))
                            }
                        )
                    )
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 220)
            .padding(.horizontal, 8)

            HStack {
                Text(verbatim: "-12 dB")
                Spacer()
                Text(verbatim: "0")
                Spacer()
                Text(verbatim: "+12 dB")
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(PMColor.textFaint)
            .padding(.horizontal, 12)

            if let headroomLoweredDB {
                EQHeadroomNote(loweredDB: headroomLoweredDB)
                    .font(.system(size: 10.5))
                    .foregroundStyle(PMColor.textFaint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
            }

            HStack {
                Text("eq_allow_unrestricted_gain")
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.text)
                Spacer()
                MacSTToggle(isOn: $bypassAntiClipping)
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
        }
        .padding(18)
        .background(PMColor.bgElev, in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
        .padding(.bottom, 22)
    }
}

private struct MacEQFader: View {
    let band: String
    @Binding var gain: Int

    /// 滑轨可用纵向高度 (跟 frame height 一致)。每 dB ≈ trackHeight/24, 拖动时
    /// 把垂直位移换算成 dB 增量。
    private let trackHeight: CGFloat = 140
    @State private var dragStartGain: Int? = nil

    private var dbPerPoint: CGFloat { trackHeight / 24 }

    var body: some View {
        VStack(spacing: 8) {
            Text(verbatim: gain > 0 ? "+\(gain)" : "\(gain)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(gain >= 0 ? PMColor.ok : PMColor.brand)

            ZStack {
                Capsule()
                    .fill(PMColor.dividerStrong)
                    .frame(width: 5, height: trackHeight)

                Rectangle()
                    .fill(PMColor.brand)
                    .frame(width: 9, height: CGFloat(abs(gain)) * dbPerPoint)
                    .cornerRadius(2)
                    .offset(y: gain >= 0
                            ? -CGFloat(abs(gain)) * dbPerPoint / 2
                            : CGFloat(abs(gain)) * dbPerPoint / 2)

                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(.white)
                    .frame(width: 15, height: 9)
                    .shadow(color: .black.opacity(0.30), radius: 3, y: 1)
                    .offset(y: CGFloat(-gain) * dbPerPoint)
            }
            .frame(width: 24, height: trackHeight)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if dragStartGain == nil { dragStartGain = gain }
                        guard let start = dragStartGain else { return }
                        let deltaDB = -g.translation.height / dbPerPoint
                        gain = max(-12, min(12, start + deltaDB.rounded().finiteInt()))
                    }
                    .onEnded { _ in dragStartGain = nil }
            )

            Text(verbatim: band)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(PMColor.textMuted)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: band))
        .accessibilityValue(Text(verbatim: gain > 0 ? "+\(gain) dB" : "\(gain) dB"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: gain = min(12, gain + 1)
            case .decrement: gain = max(-12, gain - 1)
            @unknown default: break
            }
        }
    }
}
#endif
