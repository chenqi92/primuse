#if os(tvOS)
import SwiftUI
import PrimuseKit

struct TVTuningView: View {
    static let pinKey = "primuse.tv.dsp.pinTuning"

    enum Panel: String, CaseIterable {
        case tone, graphic, filters, library, phone

        var icon: String {
            switch self {
            case .tone: "ear"
            case .graphic: "slider.vertical.3"
            case .filters: "waveform.path"
            case .library: "square.stack"
            case .phone: "iphone"
            }
        }

        var title: String {
            switch self {
            case .filters: "PEQ"
            case .graphic: String(localized: "eq_preset")
            case .tone: PMString("ext.tv.tune.tone")
            case .library: PMString("ext.tv.tune.library")
            case .phone: PMString("ext.tv.tune.phone")
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(TVStore.self) private var store
    @State private var session: TVTuningSession
    @State private var server = TVTuningServer()
    @State private var panel: Panel
    @State private var rate: Double
    @State private var zoom = false
    @State private var fine = false
    @State private var index = 0
    @State private var band = 3
    @State private var name = ""
    @State private var deleting: TVSoundSnapshot?
    @FocusState private var focusedPanel: String?

    init(sound: TVSoundSettings, panel: Panel = .tone) {
        _session = State(initialValue: TVTuningSession(sound: sound))
        _panel = State(initialValue: panel)
        _rate = State(initialValue: sound.displayRate)
    }

    private var draft: TVSoundProfile { session.draft }
    private var selection: Int { min(index, draft.filters.count - 1) }
    private var step: Double { fine ? 0.1 : 0.5 }
    private var canApply: Bool { !session.current.enabled || session.current.coefficients(sampleRate: rate) != nil }

    var body: some View {
        ZStack {
            TVAmbientBackdrop(tint: store.nowPlaying.tint, tint2: store.nowPlaying.tint2, strength: 0.58)
            VStack(alignment: .leading, spacing: 28) {
                header.focusSection().zIndex(1)
                HStack(alignment: .top, spacing: 46) {
                    sidebar.frame(width: 405).focusSection().zIndex(1)
                    VStack(spacing: 20) {
                        response
                        ScrollView(.vertical, showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 16) {
                                switch panel {
                                case .tone: tones
                                case .graphic: graphic
                                case .filters: filters
                                case .library: library
                                case .phone: phone
                                }
                            }
                            .padding(.horizontal, 20).padding(.vertical, 16)
                        }
                        .id(panel)
                        .focusSection()
                    }
                }
            }
            .padding(.horizontal, 68).padding(.vertical, 38)
            .foregroundStyle(TVColor.text)
        }
        .onExitCommand { close(apply: false) }
        .onDisappear { server.stop(); session.finish(apply: false) }
        .onChange(of: session.sound.scope) { _, _ in close(apply: false) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { close(apply: false) }
        }
        .task {
            await Task.yield()
            focusedPanel = panel.rawValue
            while !Task.isCancelled {
                let current = session.sound.displayRate
                if rate != current {
                    rate = current
                    server.stop()
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .alert(String(localized: "eq_delete_preset"), isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { item in
            Button("delete", role: .destructive) { session.sound.removeTuning(item.id) }
            Button("cancel", role: .cancel) { }
        } message: { item in Text(verbatim: item.name) }
    }

    private func close(apply: Bool) {
        server.stop()
        session.finish(apply: apply)
        dismiss()
    }

    private var header: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 20) {
                    Text(PMString("ext.tv.tune.title")).tvFont(.pageTitle).layoutPriority(1)
                    if store.hasNowPlaying {
                        Text(verbatim: store.nowPlayingItemText.title).tvFont(.body).foregroundStyle(TVColor.textMuted)
                            .minimumScaleFactor(0.95)
                    }
                }
                Text(session.sound.speaker?.name ?? session.sound.outputName)
                    .tvFont(.caption).foregroundStyle(TVColor.textMuted)
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            Spacer()
            ForEach([true, false], id: \.self) { isA in
                let selected = session.hearingA == isA
                TVPillButton(title: isA ? "A" : "B", systemImage: selected ? "speaker.wave.2.fill" : "speaker",
                             style: selected ? .solid : .glass, isSelected: selected) {
                    session.listen(toA: isA)
                }
                .accessibilityIdentifier(isA ? "tv.tune.a" : "tv.tune.b")
            }
            option("match", active: session.matching) { session.toggleMatching() }
            TVPillButton(title: String(localized: "apply_changes"), systemImage: "checkmark", style: .solid) {
                close(apply: true)
            }
            .disabled(!canApply)
            .accessibilityIdentifier("tv.tune.apply")
            TVPillButton(title: String(localized: "cancel"), systemImage: "xmark") { close(apply: false) }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(Panel.allCases, id: \.self) { item in
                TVFocusButton(radius: 18, scale: 1.025, lift: 0, action: {
                    if item != panel { server.stop(); panel = item }
                }, focusBinding: $focusedPanel, focusID: item.rawValue) { focused in
                    HStack(spacing: 18) {
                        Image(systemName: item.icon).frame(width: 38)
                        Text(item.title).lineLimit(1).minimumScaleFactor(0.72)
                        Spacer(minLength: 4)
                        if panel == item { Image(systemName: "checkmark").foregroundStyle(TVColor.brand) }
                    }
                    .tvFont(.body, weight: .medium)
                    .padding(.horizontal, 22).frame(height: 78)
                    .background(focused || panel == item ? TVColor.surfaceStrong : TVColor.card,
                                in: .rect(cornerRadius: 18))
                }
                .accessibilityAddTraits(panel == item ? .isSelected : [])
                .accessibilityIdentifier("tv.tune." + item.rawValue)
            }
            Divider().padding(.vertical, 4)
            option("fine", active: fine) { fine.toggle() }
            TVPillButton(title: PMString("ext.tv.tune.capture"), systemImage: "arrow.left.square") {
                session.setReference()
            }
            .disabled(session.hearingA || draft == session.reference)
            Spacer()
        }
    }

    private var response: some View {
        VStack(spacing: 8) {
            HStack(spacing: 24) {
                Text(PMString("ext.tv.tune.response")).tvFont(.rowTitle)
                if !store.engine.supportsDSP || !canApply {
                    Text(PMString("ext.tv.tune.unsupported")).foregroundStyle(TVColor.warn)
                } else if !session.current.enabled {
                    Text("eq_menu_off").foregroundStyle(TVColor.textMuted)
                }
                Spacer()
                Text(verbatim: "\(Int(rate)) Hz").monospacedDigit().foregroundStyle(TVColor.textMuted)
                option("zoom", active: zoom) { zoom.toggle() }
            }
            .tvFont(.caption).lineLimit(1).minimumScaleFactor(0.76)
            TVTuningCurve(profile: session.current, rate: rate, bass: zoom, accent: TVColor.brand,
                          selection: panel == .filters && !session.hearingA ? selection : nil)
                .frame(height: 212)
        }
        .padding(.horizontal, 28).padding(.vertical, 16)
        .modifier(TVSpeakerGlass(radius: 26))
    }

    private var tones: some View {
        LazyVGrid(columns: [.init(.flexible(), spacing: 24), .init(.flexible())], spacing: 16) {
            ForEach(TVTone.allCases, id: \.self) { tone in
                row(tone.title, value: draft[tone], range: tone.range, step: step, compact: true) { value in
                    session.edit { $0[tone] = value }
                }
            }
            option("adaptive", active: draft.adaptiveSibilance == true) {
                session.edit { $0.setAdaptiveSibilance($0.adaptiveSibilance != true) }
            }
        }
    }

    private var graphic: some View {
        Group {
            HStack(spacing: 22) {
                Menu {
                    if let preset = session.sound.speaker?.kind.listeningPreset {
                        Button(PMString("ext.tv.speaker.tuning", preset.name)) { setBase(preset) }
                    }
                    Button(draft.custom.localizedName) { setBase(draft.custom) }
                    ForEach(EQPreset.builtInPresets) { preset in
                        Button(preset.localizedName) { setBase(preset) }
                    }
                } label: { Text(draft.graphic.localizedName) }
                if draft.usesPEQ {
                    option("overlay", active: draft.stacked) {
                        session.edit { $0.overlaysGraphic = !$0.stacked }
                    }
                }
            }
            Menu {
                ForEach(PrimuseConstants.eqBandFrequencies.indices, id: \.self) { i in
                    Button("\(Int(PrimuseConstants.eqBandFrequencies[i])) Hz") { band = i }
                }
            } label: { Text(verbatim: "\(Int(PrimuseConstants.eqBandFrequencies[band])) Hz") }
            row(PMString("ext.tv.dsp.gain"), value: Double(draft.graphic.bands[band]), range: -12...12, step: step) { value in
                var bands = draft.graphic.bands
                bands[band] = Float(value)
                setBase(.custom(bands: bands))
            }
            row(String(localized: "rg_preamp"), value: draft.trimDB, range: -12...0, step: step) { value in
                session.edit { $0.trimDB = value }
            }
        }
    }

    private func setBase(_ preset: EQPreset) {
        session.edit { value in
            if preset.isCustom { value.custom = preset }
            value.graphic = preset
            if value.usesPEQ { value.overlaysGraphic = true }
        }
    }

    @ViewBuilder private var filters: some View {
        if draft.usesPEQ {
            filterControls
        } else {
            TVPillButton(title: draft.graphic.localizedName + " + PEQ", systemImage: "plus", style: .solid) {
                index = 0
                session.edit { $0.startOverlay() }
            }
        }
    }

    private var filterControls: some View {
        let item = draft.filters[selection]
        let frequencyStep: Double = item.frequency < 200 ? 1 : (item.frequency < 2_000 ? 10 : 100)
        return Group {
            HStack(spacing: 22) {
                Menu {
                    ForEach(draft.filters.indices, id: \.self) { i in
                        let f = draft.filters[i]
                        Button(String(format: "%d · %.0f Hz · %+.1f dB", i + 1, f.frequency, f.gain)
                               + (f.enabled ? "" : " · OFF")) { index = i }
                    }
                } label: { Text(verbatim: "\(selection + 1) / \(draft.filters.count)") }
                Menu {
                    ForEach([PEQFilter.Kind.peak, .lowShelf, .highShelf], id: \.self) { kind in
                        Button(kind.rawValue) { editFilter { $0.kind = kind } }
                    }
                } label: { Text(verbatim: item.kind.rawValue) }
                TVPillButton(title: String(localized: item.enabled ? "a11y_value_on" : "a11y_value_off"),
                             systemImage: item.enabled ? "checkmark.circle.fill" : "circle", isSelected: item.enabled) {
                    editFilter { $0.enabled.toggle() }
                }
                .accessibilityIdentifier("tv.tune.filter.enabled")
                Menu {
                    ForEach(zoom ? [20, 40, 60, 80, 100, 120, 180, 250] : [31, 62, 80, 125, 250, 500, 1000, 2000, 4000, 6500, 8000, 16000], id: \.self) { hz in
                        Button("\(hz) Hz") { editFilter { $0.frequency = Double(hz) } }
                    }
                } label: { Text(verbatim: "\(Int(item.frequency)) Hz") }
                Spacer()
                Button {
                    session.edit { $0.filters.append(.init(kind: .peak, frequency: zoom ? 80 : 1_000, gain: 0, q: 1)) }
                    index = draft.filters.count - 1
                } label: { Image(systemName: "plus") }
                .accessibilityLabel(Text("add"))
                .disabled(draft.filters.count >= ParametricEQ.maximumFilters)
                Button {
                    let i = selection
                    session.edit { $0.filters.remove(at: i) }
                    index = min(i, draft.filters.count - 1)
                } label: { Image(systemName: "minus") }
                .accessibilityLabel(Text("delete"))
                .disabled(draft.filters.count <= 1)
            }
            row(PMString("ext.tv.dsp.frequency"), value: item.frequency, range: 20...20_000, step: frequencyStep, unit: "Hz") { value in
                editFilter { $0.frequency = value }
            }
            row(PMString("ext.tv.dsp.gain"), value: item.gain, range: -12...12, step: step) { value in
                editFilter { $0.gain = value }
            }
            row("Q", value: item.q, range: 0.1...12, step: 0.1, unit: "") { value in editFilter { $0.q = value } }
            if let db = draft.importedPreamp {
                Text(String(format: "%@  %+.1f dB", String(localized: "rg_preamp"), db)).tvFont(.caption)
            }
        }
    }

    private func editFilter(_ change: (inout PEQFilter) -> Void) {
        let i = selection
        session.edit { change(&$0.filters[i]) }
    }

    private var library: some View {
        let items = session.sound.savedTunings
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Group {
            HStack(spacing: 24) {
                TVTextFieldBox {
                    TextField("eq_preset_name_placeholder", text: $name)
                        .onChange(of: name) { _, new in if new.count > 48 { name = String(new.prefix(48)) } }
                }
                TVPillButton(title: String(localized: "eq_save_as_preset"), systemImage: "plus") {
                    if session.sound.saveTuning(name: clean, profile: session.current) { name = "" }
                }
                .disabled(clean.isEmpty || items.count >= TVSoundSnapshot.limit || !canApply ||
                          items.contains { $0.name.localizedCaseInsensitiveCompare(clean) == .orderedSame })
                Text(verbatim: "\(items.count) / \(TVSoundSnapshot.limit)").tvFont(.caption)
            }
            ForEach(items) { item in
                HStack(spacing: 26) {
                    TVFocusButton(radius: 18, scale: 1.02, lift: 0, action: {
                        index = 0
                        session.load(item.profile)
                    }) { focused in
                        HStack {
                            Image(systemName: session.current == item.profile ? "checkmark.circle.fill" : "waveform")
                            Text(item.name).lineLimit(1)
                            Spacer()
                            Text(item.profile.preset.localizedName).foregroundStyle(TVColor.textMuted)
                        }
                        .tvFont(.body).padding(22)
                        .background(focused ? TVColor.surfaceStrong : TVColor.card, in: .rect(cornerRadius: 18))
                    }
                    Button { deleting = item } label: { Image(systemName: "trash") }
                        .accessibilityLabel(Text("delete"))
                }
            }
        }
    }

    private var phone: some View {
        HStack(spacing: 38) {
            if let link = server.link { TVQRCode(content: link.qrContent, size: 292) }
            VStack(alignment: .leading, spacing: 24) {
                if server.connected {
                    Label(PMString("ext.tv.tune.connected"), systemImage: "checkmark.circle.fill").tvFont(.sectionTitle)
                } else {
                    Text(PMString("ext.tv.tune.scan")).tvFont(.body)
                    Text("REW  ·  Equalizer APO  ·  TXT").tvFont(.caption).foregroundStyle(TVColor.textMuted)
                }
                if server.connected || server.link != nil {
                    TVPillButton(title: PMString("ext.tv.tune.disconnect"), systemImage: "xmark") { server.stop() }
                } else {
                    TVPillButton(title: server.failed ? String(localized: "retry") : PMString("ext.tv.tune.phone"),
                                 systemImage: "qrcode", style: .solid) {
                        session.listen(toA: false)
                        server.start(session: session)
                    }
                    .accessibilityIdentifier("tv.tune.pair")
                }
            }
            Spacer()
        }
        .padding(24).tvPanel()
    }

    private func option(_ key: String, active: Bool, action: @escaping () -> Void) -> some View {
        TVPillButton(title: PMString("ext.tv.tune.\(key)"), systemImage: active ? "checkmark.circle.fill" : "circle",
                     isSelected: active, action: action)
            .accessibilityIdentifier("tv.tune." + key)
    }

    private func row(_ title: String, value: Double, range: ClosedRange<Double>, step: Double, unit: String = "dB", compact: Bool = false,
                     change: @escaping (Double) -> Void) -> some View {
        func move(_ sign: Double) {
            change(min(range.upperBound, max(range.lowerBound, ((value + sign * step) * 10).rounded() / 10)))
        }
        return HStack(spacing: compact ? 12 : 24) {
            Text(title).tvFont(.body, weight: .medium).lineLimit(compact ? 2 : 1).minimumScaleFactor(0.72)
            Spacer(minLength: 0)
            Button { move(-1) } label: { Image(systemName: "minus") }
                .disabled(value <= range.lowerBound).accessibilityLabel(Text(verbatim: title + " −"))
            Text(verbatim: String(format: unit == "Hz" ? "%.0f " : (unit.isEmpty ? "%.1f" : "%+.1f "), value) + unit)
                .tvFont(compact ? .caption : .body).monospacedDigit().frame(width: compact ? 116 : 180)
            Button { move(1) } label: { Image(systemName: "plus") }
                .disabled(value >= range.upperBound).accessibilityLabel(Text(verbatim: title + " +"))
        }
        .padding(.horizontal, compact ? 18 : 26).padding(.vertical, 12).tvPanel(radius: 20)
    }
}
#endif
