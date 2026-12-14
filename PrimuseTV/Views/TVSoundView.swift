#if os(tvOS)
import SwiftUI
import PrimuseKit

struct TVSoundView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var sound = TVSoundSettings.shared
    @State private var band = 5
    @State private var filterIndex = 0
    @State private var showsSpeakers = false
    @State private var showsTuning = false
    @AppStorage(TVTuningView.pinKey) private var pinTuning = false
    @FocusState private var focusedBand: Int?
    @FocusState private var focusedPreset: String?

    private var profile: TVSoundProfile { sound.profile }
    private var filter: Int { min(filterIndex, profile.filters.count - 1) }
    private var output: String { sound.outputName.isEmpty ? String(localized: "eq_device_unavailable") : sound.outputName }

    var body: some View {
        ZStack {
            TVAmbientBackdrop(strength: 0.36)
            VStack(alignment: .leading, spacing: 28) {
                HStack(spacing: 28) {
                    Text("audio_effects").tvFont(.pageTitle)
                    Text(verbatim: "DSP").tvFont(.sectionTitle).foregroundStyle(TVColor.textFaint)
                    speakerButton
                    Spacer()
                    if !store.engine.supportsDSP {
                        Text("eq_direct_unsupported_format_title").tvFont(.caption).foregroundStyle(TVColor.textMuted)
                    }
                    toggle("power", title: String(localized: profile.enabled ? "a11y_value_on" : "a11y_value_off"), value: profile.enabled) {
                        sound.profile.enabled.toggle()
                    }
                    .accessibilityIdentifier("tv.dsp.power")
                    TVPillButton(title: String(localized: "eq_reset"), systemImage: "arrow.counterclockwise") {
                        sound.profile = TVSoundProfile()
                        band = 5
                        filterIndex = 0
                    }
                    Menu {
                        Button(PMString("ext.tv.tune.title"), systemImage: "slider.horizontal.2.square") {
                            showsTuning = true
                        }
                        Toggle(PMString("ext.tv.tune.pin"), isOn: $pinTuning)
                    } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel(Text("more"))
                    .accessibilityIdentifier("tv.dsp.more")
                }
                .focusSection()
                HStack(alignment: .top, spacing: 54) {
                    presets.frame(width: 430).focusSection()
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 26) {
                            HStack {
                                Text(sound.presetName).tvFont(.sectionTitle).lineLimit(1).minimumScaleFactor(0.75)
                                Spacer()
                                if sound.outputID.isEmpty {
                                    Text(output).tvFont(.caption).foregroundStyle(TVColor.textMuted)
                                } else {
                                    Menu {
                                        Toggle("eq_device_section_title", isOn: Binding(
                                            get: { sound.followsOutput }, set: { sound.followsOutput = $0 }
                                        ))
                                    } label: {
                                        Label(output, systemImage: sound.followsOutput ? "checkmark.circle.fill" : "hifispeaker.2")
                                            .tvFont(.caption).lineLimit(1)
                                    }
                                    .accessibilityIdentifier("tv.dsp.output")
                                }
                            }
                            if profile.usesPEQ { parametric } else { graphic }
                            controlRow(title: String(localized: "rg_preamp"), value: profile.trimDB, range: -12...0, step: 0.5) {
                                sound.profile.trimDB = $0
                            }
                            HStack(spacing: 26) {
                                toggle("waveform.path", title: String(localized: "compressor_enabled"), value: profile.compressor) {
                                    sound.profile.compressor.toggle()
                                }
                                toggle("waveform.path.ecg", title: PMString("ext.tv.dsp.limiter"), value: profile.limiter) {
                                    sound.profile.limiter.toggle()
                                }
                            }
                            if profile.compressor {
                                controlRow(title: String(localized: "compressor_threshold"), value: profile.threshold,
                                           range: -36 ... -3, step: 1) { sound.profile.threshold = $0 }
                            }
                        }
                        .padding(.horizontal, 20).padding(.vertical, 22)
                    }
                    .focusSection()
                }
            }
            .padding(.horizontal, 68).padding(.vertical, 38)
            .foregroundStyle(TVColor.text)
        }
        .onExitCommand { dismiss() }
        .tvFullScreenCover(isPresented: $showsSpeakers) { TVSpeakerPicker(sound: sound) }
        .tvFullScreenCover(isPresented: $showsTuning) { TVTuningView(sound: sound) }
        .onChange(of: sound.speaker?.id) { _, _ in
            band = 5
            filterIndex = 0
        }
        .onAppear { sound.refreshOutput() }
        .task {
            await Task.yield()
            focusedPreset = profile.preset.id
        }
    }

    private var speakerButton: some View {
        let speaker = sound.speaker
        let title = PMString("ext.tv.speaker.title")
        return TVFocusButton(radius: 32, scale: 1.03, lift: 0, action: { showsSpeakers = true }) { focused in
            HStack(spacing: 14) {
                Image(systemName: speaker?.icon ?? "hifispeaker.2.fill")
                    .foregroundStyle(focused ? TVColor.brand : TVColor.text)
                Text(speaker?.name ?? title)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Image(systemName: "chevron.forward").font(.system(size: 19, weight: .bold))
                    .foregroundStyle(TVColor.textMuted)
            }
            .tvFont(.rowTitle)
            .padding(.horizontal, 26).frame(height: 64)
            .modifier(TVSpeakerGlass(radius: 32))
        }
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: speaker?.name ?? ""))
        .accessibilityIdentifier("tv.dsp.speakers")
    }

    private var presets: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                option(profile.custom.localizedName, id: profile.custom.id, selected: !profile.usesPEQ && profile.graphic.isCustom) {
                    sound.profile.select(profile.custom)
                }
                option("PEQ", id: "tv.peq", selected: profile.usesPEQ) {
                    var value = profile
                    value.enabled = true
                    value.usesPEQ = true
                    sound.profile = value
                }
                if pinTuning {
                    TVPillButton(title: PMString("ext.tv.tune.title"), systemImage: "slider.horizontal.2.square") {
                        showsTuning = true
                    }
                    .accessibilityIdentifier("tv.dsp.advanced")
                }
                Divider().padding(.vertical, 4)
                if let preset = sound.speaker?.kind.listeningPreset {
                    option(PMString("ext.tv.speaker.tuning", preset.name), id: preset.id,
                           selected: !profile.usesPEQ && profile.graphic.id == preset.id) {
                        sound.profile.select(preset)
                    }
                }
                ForEach(EQPreset.builtInPresets) { preset in
                    option(preset.localizedName, id: preset.id, selected: !profile.usesPEQ && profile.graphic.id == preset.id) {
                        sound.profile.select(preset)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 20)
        }
        .tvScrollEdgeFade()
    }

    private func option(_ name: String, id: String, selected: Bool, action: @escaping () -> Void) -> some View {
        TVFocusButton(radius: 16, scale: 1.025, lift: 0, action: action,
                      focusBinding: $focusedPreset, focusID: id) { focused in
            HStack {
                Text(name).tvFont(.body, weight: .medium).lineLimit(1).minimumScaleFactor(0.75)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(TVColor.brand) }
            }
            .padding(.horizontal, 24).frame(height: 66)
            .background(focused || selected ? TVColor.surfaceStrong : TVColor.card, in: .rect(cornerRadius: 16))
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var graphic: some View {
        VStack(spacing: 18) {
            HStack(spacing: 10) {
                ForEach(0..<PrimuseConstants.eqBandCount, id: \.self) { index in
                    graphicBand(index)
                }
            }
            .focusSection()
            controlRow(title: frequency(band) + (band < 5 ? " Hz" : "Hz"), value: Double(profile.graphic.bands[band]), range: -12...12, step: 0.5) {
                sound.profile.setBand(band, gain: Float($0))
            }
        }
        .onChange(of: focusedBand) { _, value in if let value { band = value } }
    }

    private func frequency(_ index: Int) -> String {
        let hz = Int(PrimuseConstants.eqBandFrequencies[index])
        return hz >= 1_000 ? "\(hz / 1_000)k" : "\(hz)"
    }

    private func graphicBand(_ index: Int) -> some View {
        let gain = profile.graphic.bands[index]
        let y = -CGFloat(gain) * 7
        return Menu {
            ForEach((-12...12).reversed(), id: \.self) { value in
                Button(String(format: "%+d dB", value)) { sound.profile.setBand(index, gain: Float(value)) }
            }
        } label: {
            VStack(spacing: 12) {
                Text(verbatim: String(format: "%+.1f", gain)).monospacedDigit().tvFont(.meta)
                ZStack {
                    Capsule().fill(TVColor.surfaceStrong).frame(width: 8, height: 184)
                    Rectangle().fill(TVColor.textFaint).frame(width: 28, height: 2)
                    Capsule().fill(TVColor.brand).frame(width: 8, height: abs(y)).offset(y: y / 2)
                    Capsule().fill(band == index ? TVColor.brand : TVColor.text)
                        .frame(width: 36, height: 12).offset(y: y)
                }
                Text(frequency(index)).tvFont(.caption).monospacedDigit()
            }
            .frame(maxWidth: .infinity).padding(.vertical, 16)
            .background(TVColor.card, in: .rect(cornerRadius: 20))
            .tvFocusRing(focusedBand == index, radius: 20, lift: 0)
        }
        .buttonStyle(TVBareButtonStyle())
        .focusEffectDisabled()
        .focused($focusedBand, equals: index)
        .accessibilityLabel(Text(verbatim: "\(Int(PrimuseConstants.eqBandFrequencies[index])) Hz"))
        .accessibilityValue(Text(verbatim: "\(gain) dB"))
    }

    private var parametric: some View {
        let item = profile.filters[filter]
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 24) {
                Menu {
                    ForEach(profile.filters.indices, id: \.self) { i in
                        Button(String("#\(i + 1)   \(Int(profile.filters[i].frequency)) Hz") + (profile.filters[i].enabled ? "" : " · OFF")) { filterIndex = i }
                    }
                } label: { Text(verbatim: "#\(filter + 1) / \(profile.filters.count)") }
                Menu {
                    ForEach([PEQFilter.Kind.peak, .lowShelf, .highShelf], id: \.self) { kind in
                        Button(kind.rawValue) { sound.profile.filters[filter].kind = kind }
                    }
                } label: { Text(verbatim: item.kind.rawValue) }
                Menu {
                    ForEach(PrimuseConstants.eqBandFrequencies, id: \.self) { hz in
                        Button(String(Int(hz)) + " Hz") { sound.profile.filters[filter].frequency = Double(hz) }
                    }
                } label: { Text(verbatim: String(Int(item.frequency)) + " Hz") }
                Spacer()
                Button {
                    sound.profile.filters.append(.init(kind: .peak, frequency: 1_000, gain: 0, q: 1))
                    filterIndex = profile.filters.count - 1
                } label: { Image(systemName: "plus") }
                .disabled(profile.filters.count >= ParametricEQ.maximumFilters)
                .accessibilityLabel(Text("add"))
                Button { sound.profile.filters.remove(at: filter) } label: { Image(systemName: "minus") }
                    .disabled(profile.filters.count == 1)
                    .accessibilityLabel(Text("delete"))
            }
            controlRow(title: PMString("ext.tv.dsp.frequency"), value: item.frequency, range: 20...20_000, step: item.frequency < 200 ? 1 : (item.frequency < 2_000 ? 10 : 100), unit: "Hz") {
                sound.profile.filters[filter].frequency = $0
            }
            controlRow(title: "Q", value: item.q, range: 0.1...12, step: 0.1, unit: "") { sound.profile.filters[filter].q = $0 }
            controlRow(title: PMString("ext.tv.dsp.gain"), value: item.gain, range: -12...12, step: 0.5) {
                sound.profile.filters[filter].gain = $0
            }
        }
        .padding(16).tvPanel()
    }

    private func toggle(_ icon: String, title: String, value: Bool, action: @escaping () -> Void) -> some View {
        TVPillButton(title: title, systemImage: value ? "checkmark.circle.fill" : icon,
                     style: value ? .solid : .glass, action: action)
            .accessibilityValue(Text(value ? "a11y_value_on" : "a11y_value_off"))
            .accessibilityAddTraits(value ? .isSelected : [])
    }

    private func controlRow(title: String, value: Double, range: ClosedRange<Double>,
                            step: Double, unit: String = "dB", change: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 24) {
            Text(title).tvFont(.body, weight: .medium)
            Spacer()
            Button { change(max(range.lowerBound, value - step)) } label: { Image(systemName: "minus") }
                .disabled(value <= range.lowerBound)
                .accessibilityLabel(Text(verbatim: title + " −"))
            Text(verbatim: String(format: unit == "Hz" ? "%.0f " : (unit.isEmpty ? "%.1f" : "%+.1f "), value) + unit)
                .tvFont(.body).monospacedDigit().frame(width: 180)
            Button { change(min(range.upperBound, value + step)) } label: { Image(systemName: "plus") }
                .disabled(value >= range.upperBound)
                .accessibilityLabel(Text(verbatim: title + " +"))
        }
        .padding(.horizontal, 26).padding(.vertical, 14)
        .tvPanel(radius: 20)
    }
}
#endif
