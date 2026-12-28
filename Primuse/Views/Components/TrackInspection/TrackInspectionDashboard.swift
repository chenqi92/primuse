import SwiftUI
import PrimuseKit

struct TrackInspectionDashboard: View {
    let result: TrackInspection
    let transcoded: Bool
    var isComputingPrecision = false
    var precisionProgress: Double? = nil
    var onRequestPrecision: (() -> Void)? = nil
    @State private var selection: Int?
    @State private var isWaveformExpanded = false
    @State private var isSpectrumExpanded = false
    @Environment(\.dynamicTypeSize) private var textSize

    private var index: Int {
        selection ?? result.attacks.indices.max(by: { result.attacks[$0].rise < result.attacks[$1].rise }) ?? 0
    }

    private var attack: TrackInspection.Attack? {
        result.attacks.indices.contains(index) ? result.attacks[index] : nil
    }

    private var selectedTime: Double? { attack.map { $0.time / result.duration } }

    var body: some View {
        #if os(tvOS)
        HStack(alignment: .top, spacing: 56) {
            VStack(alignment: .leading, spacing: 26) { source; overview }
                .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 36) { metrics; precisionControl; transients }
                .frame(width: 620)
        }
        #else
        VStack(alignment: .leading, spacing: 16) {
            source
            metrics
            precisionControl
            overview
            transients
        }
        #endif
    }

    private var source: some View {
        HStack(spacing: 6) {
            if transcoded {
                Text("inspection_copy")
                Text(verbatim: "·")
            }
            Text(verbatim: "\(number(result.sampleRate / 1000, places: 3)) kHz · \(result.channels) ch")
            Spacer()
            Text(verbatim: clock(result.duration))
        }
        .font(.subheadline.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1).minimumScaleFactor(0.75)
    }

    private var metrics: some View {
        #if os(tvOS)
        let count = 2
        #else
        let count = textSize.isAccessibilitySize ? 1 : 3
        #endif
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: count),
                         alignment: .leading, spacing: 14) {
            metric("inspection_sample", result.samplePeakDBFS, "dBFS")
            metric("inspection_true", result.truePeakDBTP, "dBTP")
            metric("inspection_clips", text: result.suspectedClips.formatted(), unit: "", mark: result.suspectedClips > 0)
            metric("inspection_loudness", result.integratedLUFS, "LUFS")
            metric("inspection_range", result.loudnessRangeLU, "LU")
            metric("inspection_plr", result.peakToLoudness, "dB")
        }
    }

    private func metric(_ title: LocalizedStringKey, _ value: Double?, _ unit: String) -> some View {
        metric(title, text: value.map { number($0, places: 1, fixed: true) } ?? "—", unit: unit)
    }

    private func metric(_ title: LocalizedStringKey, text: String, unit: String, mark: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                if mark { Circle().fill(.orange).frame(width: 7, height: 7) }
                Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(verbatim: text).font(.headline.monospacedDigit())
                if !unit.isEmpty { Text(verbatim: unit).font(.caption2).foregroundStyle(.secondary) }
            }
            .lineLimit(1).minimumScaleFactor(0.75)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var precisionControl: some View {
        if result.isFastOverview, let onRequestPrecision {
            HStack(spacing: 10) {
                if isComputingPrecision {
                    ProgressView()
                        #if !os(tvOS)
                        .controlSize(.small)
                        #endif
                    if let precisionProgress {
                        Text(verbatim: precisionProgress.formatted(.percent.precision(.fractionLength(0))))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    #if os(tvOS)
                    TVPillButton(
                        title: String(localized: "inspection_compute_precise"),
                        systemImage: "waveform.path.ecg",
                        action: onRequestPrecision
                    )
                    #else
                    Button {
                        onRequestPrecision()
                    } label: {
                        Label("inspection_compute_precise", systemImage: "waveform.path.ecg")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    #endif
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("player_backdrop_visualizer_waveform").font(.headline)
                Spacer()
                Text(verbatim: "±1 · RMS").foregroundStyle(.secondary).font(.caption)
                chartExpandButton(isExpanded: $isWaveformExpanded)
            }
            TrackWaveform(result: result, selected: selectedTime)
                .frame(height: isWaveformExpanded ? expandedWaveformHeight : plotHeight)
                .clipShape(.rect(cornerRadius: 9))
                .accessibilityLabel(Text("player_backdrop_visualizer_waveform"))
                #if !os(tvOS)
                .overlay {
                    GeometryReader { proxy in
                        Color.clear.contentShape(Rectangle()).onTapGesture { point in
                            if result.attacks.isEmpty {
                                withAnimation(.easeInOut(duration: 0.2)) { isWaveformExpanded.toggle() }
                            } else {
                                let time = point.x / max(1, proxy.size.width) * result.duration
                                selection = result.attacks.indices.min {
                                    abs(result.attacks[$0].time - time) < abs(result.attacks[$1].time - time)
                                }
                            }
                        }
                    }
                }
                #endif
            HStack {
                Text("player_backdrop_visualizer_spectrum").font(.headline)
                Spacer()
                TrackSpectrogram.scale
                chartExpandButton(isExpanded: $isSpectrumExpanded)
            }
            TrackSpectrogram(result: result, selected: selectedTime, isExpanded: isSpectrumExpanded)
                .frame(height: isSpectrumExpanded ? expandedSpectrumHeight : plotHeight * 1.35)
                .clipShape(.rect(cornerRadius: 9))
                .accessibilityLabel(Text("player_backdrop_visualizer_spectrum"))
                #if !os(tvOS)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isSpectrumExpanded.toggle()
                    }
                }
                #endif
            HStack {
                Text(verbatim: "0:00")
                Spacer()
                Text(verbatim: clock(result.duration / 2))
                Spacer()
                Text(verbatim: clock(result.duration))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .environment(\.layoutDirection, .leftToRight)
        }
    }

    private func chartExpandButton(isExpanded: Binding<Bool>) -> some View {
        let symbol = isExpanded.wrappedValue
            ? "arrow.down.right.and.arrow.up.left"
            : "arrow.up.left.and.arrow.down.right"
        let labelKey: LocalizedStringKey = isExpanded.wrappedValue
            ? "inspection_collapse_chart"
            : "inspection_expand_chart"
        #if os(tvOS)
        return TVFocusButton(radius: 10, action: {
            withAnimation(.easeInOut(duration: 0.2)) { isExpanded.wrappedValue.toggle() }
        }) { focused in
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 38)
                .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
                .background(focused ? TVColor.focusFill : TVColor.surfaceStrong)
        }
        .accessibilityLabel(Text(labelKey))
        #else
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) { isExpanded.wrappedValue.toggle() }
        } label: {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(labelKey))
        #endif
    }

    private var plotHeight: CGFloat {
        #if os(tvOS)
        165
        #else
        80
        #endif
    }

    private var expandedWaveformHeight: CGFloat {
        #if os(tvOS)
        280
        #else
        200
        #endif
    }

    private var expandedSpectrumHeight: CGFloat {
        #if os(tvOS)
        420
        #else
        360
        #endif
    }

    private var transients: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("inspection_attack").font(.headline)
                Spacer()
                if let attack {
                    Text(verbatim: "\(number(20 * log10(Double(attack.envelope[attack.peakIndex])), places: 1)) dBFS")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(verbatim: clock(attack.time, detailed: true)).font(.subheadline.monospacedDigit())
                }
            }
            if let attack {
                TrackAttackPlot(attack: attack)
                    .frame(height: plotHeight)
                    .clipShape(.rect(cornerRadius: 9))
                HStack {
                    let ms = attack.sampleSeconds * 1000
                    let before = Int((Double(attack.peakIndex) * ms).rounded())
                    let after = Int((Double(attack.envelope.count - 1 - attack.peakIndex) * ms).rounded())
                    Text(verbatim: "−\(before) ms")
                    Spacer()
                    Text(verbatim: "+\(after) ms")
                }
                .environment(\.layoutDirection, .leftToRight)
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("inspection_rise").foregroundStyle(.secondary).font(.caption)
                        Text(verbatim: attack.riseMilliseconds < 1 ? "<1 ms" : "\(number(attack.riseMilliseconds, places: 1)) ms")
                            .font(.headline.monospacedDigit())
                    }
                    .accessibilityElement(children: .combine)
                    Spacer()
                    if result.attacks.count > 1 {
                        HStack(spacing: stepSpacing) {
                            stepButton(-1, "chevron.left", "inspection_previous")
                            Text(verbatim: "\(index + 1) / \(result.attacks.count)")
                                .font(.caption.monospacedDigit()).fixedSize()
                            stepButton(1, "chevron.right", "inspection_next")
                        }
                        .environment(\.layoutDirection, .leftToRight)
                    }
                }
            } else {
                Text("inspection_no_attack").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private var stepSpacing: CGFloat {
        #if os(tvOS)
        20
        #else
        6
        #endif
    }

    private func stepButton(_ step: Int, _ symbol: String, _ label: LocalizedStringKey) -> some View {
        let advance = {
            let count = result.attacks.count
            selection = (index + step + count) % count
        }
        #if os(tvOS)
        return TVFocusButton(radius: 14, action: advance) { focused in
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .semibold))
                .frame(width: 78, height: 66)
                .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
                .background(focused ? TVColor.focusFill : TVColor.surfaceStrong)
        }
        .accessibilityLabel(Text(label))
        #else
        return Button(action: advance) {
            Image(systemName: symbol).frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .accessibilityLabel(Text(label))
        .buttonStyle(.borderless)
        .frame(minWidth: 40, minHeight: 40)
        #endif
    }

    private func number(_ value: Double, places: Int, fixed: Bool = false) -> String {
        let precision = (fixed ? places : 0)...places
        return value.formatted(.number.precision(.fractionLength(precision)))
    }

    private func clock(_ time: Double, detailed: Bool = false) -> String {
        let ms = Int((time * 1000).rounded())
        let prefix = String(format: "%d:%02d", ms / 60000, ms / 1000 % 60)
        return detailed ? prefix + String(format: ".%03d", ms % 1000) : prefix
    }
}
