#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import PrimuseKit

struct TVTuningRemotePresenter: ViewModifier {
    @State private var link: TVTuningLink?

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                if let target = TVTuningLink(url: url) { link = target }
            }
            .sheet(item: $link) { target in TVTuningRemoteView(link: target) }
    }
}

@MainActor @Observable
final class TVTuningRemote {
    private(set) var profile: TVSoundProfile?
    private(set) var rate = 48_000.0
    private(set) var failed = false
    private(set) var sending = false
    @ObservationIgnored private var channel: TVTuningChannel?
    private var pending: TVSoundProfile?
    @ObservationIgnored private var scheduled: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
}

extension TVTuningRemote {
    var synchronizing: Bool { sending || pending != nil }

    func connect(_ peer: TVTuningChannel) {
        stop()
        failed = false
        channel = peer
        peer.start { [weak self, weak peer] message in
            guard let self, let peer, self.channel === peer else { return }
            switch message {
            case .ready(let initial, let rate) where self.profile == nil:
                guard initial.isValid, (8_000...768_000).contains(rate) else { peer.stop(); return }
                self.timeout?.cancel()
                self.rate = rate
                self.profile = initial
            case .applied where self.sending:
                self.timeout?.cancel()
                self.sending = false
                self.schedule()
            default: peer.stop()
            }
        } ended: { [weak self, weak peer] in
            guard let self, let peer, self.channel === peer else { return }
            self.stop()
            self.failed = true
        }
        peer.send(.join)
        waitForReply()
    }

    func stop() {
        scheduled?.cancel()
        scheduled = nil
        timeout?.cancel()
        timeout = nil
        sending = false
        pending = nil
        profile = nil
        let peer = channel
        channel = nil
        peer?.stop()
    }

    func edit(_ change: (inout TVSoundProfile) -> Void) {
        guard var value = profile else { return }
        change(&value)
        value.enabled = true
        guard value.isValid, value != profile, value.coefficients(sampleRate: rate) != nil else { return }
        profile = value
        pending = value
        schedule()
    }

    // Let the curve follow the finger immediately. Keep only the latest unsent edit.
    private func schedule() {
        guard !sending, scheduled == nil, pending != nil else { return }
        scheduled = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, let self, let value = self.pending, let channel = self.channel else { return }
            self.scheduled = nil
            self.pending = nil
            self.sending = true
            channel.send(.edit(value))
            self.waitForReply()
        }
    }

    private func waitForReply() {
        timeout?.cancel()
        timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled { self?.channel?.stop() }
        }
    }
}

struct TVTuningRemoteView: View {
    let link: TVTuningLink
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var remote = TVTuningRemote()
    @State private var error: String?
    @State private var reading = false
    @State private var imported: ParametricEQ?

    var body: some View {
        NavigationStack {
            Group {
                if let profile = remote.profile {
                    TVTuningPhoneEditor(profile: profile, rate: remote.rate, edit: remote.edit) { reading = true }
                } else if remote.failed {
                    ContentUnavailableView(PMString("ext.tv.tune.disconnected"), systemImage: "wifi.exclamationmark",
                                           description: Text(PMString("ext.tv.tune.scan")))
                } else { ProgressView() }
            }
            .navigationTitle(PMString("ext.tv.tune.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }.disabled(remote.synchronizing)
                }
            }
            .fileImporter(isPresented: $reading, allowedContentTypes: [.plainText, .text]) { result in
                do {
                    let url = try result.get()
                    let rate = remote.rate
                    Task {
                        do { imported = try await Self.load(url, rate: rate) }
                        catch { self.error = message(error) }
                    }
                } catch { self.error = message(error) }
            }
            .alert(EQText("importFailed"), isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) { Button("done", role: .cancel) {} } message: { Text(error ?? "") }
            .alert(EQText("importFile"), isPresented: Binding(
                get: { imported != nil }, set: { if !$0 { imported = nil } }
            ), presenting: imported) { eq in
                Button(EQText("apply")) { remote.edit { $0.replacePEQ(eq) } }
                Button("cancel", role: .cancel) {}
            } message: { eq in
                Text(verbatim: String(format: "PEQ × %d   ·   %@ %+.1f dB", eq.filters.count, String(localized: "rg_preamp"), eq.preamp))
            }
        }
        .interactiveDismissDisabled(remote.synchronizing)
        .onAppear { if remote.profile == nil { remote.connect(TVTuningChannel(link: link)) } }
        .onDisappear { remote.stop() }
        .onChange(of: phase) { _, new in
            if new == .background { remote.stop(); dismiss() }
        }
    }

    nonisolated private static func load(_ url: URL, rate: Double) async throws -> ParametricEQ {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: EqualizerAPOParser.maximumBytes + 1) ?? Data()
        guard data.count <= EqualizerAPOParser.maximumBytes else { throw PEQImportError.tooLarge }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            throw PEQImportError.empty
        }
        return try TVTuningImport.parse(text, sampleRate: rate)
    }

    private func message(_ error: Error) -> String {
        switch error {
        case PEQImportError.unsupportedLine(let line): EQText("unsupportedLine", line)
        case PEQImportError.invalidValue(0): EQText("unsupportedRate")
        case PEQImportError.invalidValue(let line): EQText("invalidValue", line)
        case PEQImportError.tooManyFilters: EQText("tooManyFilters", ParametricEQ.maximumFilters)
        case PEQImportError.tooLarge: EQText("tooLarge")
        case PEQImportError.empty: EQText("empty")
        default: error.localizedDescription
        }
    }
}

struct TVTuningPhoneEditor: View {
    let profile: TVSoundProfile
    let rate: Double
    let edit: ((inout TVSoundProfile) -> Void) -> Void
    let importFile: () -> Void
    @State private var selected = 0
    @State private var bass = false
    @State private var tone = false

    private var index: Int { min(selected, profile.filters.count - 1) }
    private var item: PEQFilter { profile.filters[index] }

    var body: some View {
        Form {
            Section {
                outputHeader
                response
                Picker(PMString("ext.tv.tune.title"), selection: $tone) {
                    Text(verbatim: "PEQ").tag(false)
                    Text(PMString("ext.tv.tune.tone")).tag(true)
                }
                .pickerStyle(.segmented)
            }
            if tone { tones } else { filters }
            Section {
                Button(action: importFile) { Label(EQText("importFile"), systemImage: "square.and.arrow.down") }
                    .accessibilityIdentifier("tv.remote.import")
            } footer: { Text(verbatim: "REW  ·  Equalizer APO  ·  TXT") }
        }
    }

    private var outputHeader: some View {
        HStack {
            Label { Text(verbatim: "Apple TV") } icon: { Image(systemName: "appletv.fill") }
                .font(.subheadline.bold())
            Spacer()
            Button { bass.toggle() } label: {
                Label(PMString("ext.tv.tune.zoom"), systemImage: bass ? "minus.magnifyingglass" : "plus.magnifyingglass")
                    .font(.subheadline)
            }
            .buttonStyle(.borderless)
            .accessibilityAddTraits(bass ? .isSelected : [])
        }
    }

    private var response: some View {
        let update: ((Int, Double, Double) -> Void)? = tone ? nil : { i, hz, gain in drag(i, hz, gain) }
        return TVTuningCurve(profile: profile, rate: rate, bass: bass, accent: .accentColor,
                             selection: tone ? nil : index, onDrag: update)
            .frame(height: 178)
            .listRowInsets(EdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10))
    }

    private func drag(_ i: Int, _ hz: Double, _ gain: Double) {
        selected = i
        edit { value in
            value.startOverlay()
            guard value.filters.indices.contains(i) else { return }
            value.filters[i].frequency = hz
            value.filters[i].gain = gain
            value.filters[i].enabled = true
        }
    }

    private var tones: some View {
        Section {
            ForEach(TVTone.allCases, id: \.self) { key in
                slider(key.title, value: profile[key], range: key.range, step: 0.1, format: "%+.1f dB") { value in
                    edit { $0[key] = value }
                }
            }
            Toggle(PMString("ext.tv.tune.adaptive"), isOn: Binding(get: { profile.adaptiveSibilance == true }, set: { active in
                edit { $0.setAdaptiveSibilance(active) }
            }))
        }
    }

    @ViewBuilder private var filters: some View {
        if !profile.usesPEQ {
            Section {
                Button(profile.graphic.localizedName + " + PEQ") { edit { $0.startOverlay() }; selected = 0 }
            }
        } else {
            Section {
                HStack {
                    Picker(PMString("ext.tv.dsp.frequency"), selection: Binding(get: { index }, set: { selected = $0 })) {
                        ForEach(profile.filters.indices, id: \.self) { i in
                            Text(verbatim: String(format: "%d · %.0f Hz", i + 1, profile.filters[i].frequency)).tag(i)
                        }
                    }
                    Button {
                        edit { $0.filters.append(.init(kind: .peak, frequency: bass ? 80 : 1000, gain: 0, q: 1)) }
                        selected = min(profile.filters.count, ParametricEQ.maximumFilters - 1)
                    } label: { Image(systemName: "plus.circle") }
                    .accessibilityLabel(Text("add"))
                    .disabled(profile.filters.count >= ParametricEQ.maximumFilters)
                    Button(role: .destructive) {
                        let i = index
                        edit { $0.filters.remove(at: i) }
                        selected = max(0, index - 1)
                    } label: { Image(systemName: "minus.circle") }
                    .accessibilityLabel(Text("delete"))
                    .disabled(profile.filters.count < 2)
                }
                .buttonStyle(.borderless)
                Toggle(isOn: filterBinding(\.enabled)) {
                    Picker(String(localized: "eq_preset"), selection: filterBinding(\.kind)) {
                        ForEach([PEQFilter.Kind.peak, .lowShelf, .highShelf], id: \.self) { kind in
                            Text(verbatim: kind.rawValue).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                slider(PMString("ext.tv.dsp.frequency"), value: log10(max(20, item.frequency)),
                       range: log10(20.0)...log10(min(rate * 0.49, bass ? 250 : 20_000)), step: 0.0001,
                       format: "%.0f Hz", display: item.frequency) { value in
                    let hz = pow(10, value).rounded()
                    filterBinding(\.frequency).wrappedValue = hz
                }
                slider(PMString("ext.tv.dsp.gain"), value: item.gain, range: -12...12, step: 0.1, format: "%+.1f dB") {
                    filterBinding(\.gain).wrappedValue = $0
                }
                slider("Q", value: item.q, range: 0.1...12, step: 0.1, format: "%.1f") { filterBinding(\.q).wrappedValue = $0 }
                Toggle(PMString("ext.tv.tune.overlay") + " · " + profile.graphic.localizedName,
                       isOn: Binding(get: { profile.stacked }, set: { flag in edit { $0.overlaysGraphic = flag } }))
            }
        }
    }

    private func filterBinding<Value>(_ key: WritableKeyPath<PEQFilter, Value>) -> Binding<Value> {
        Binding(get: { item[keyPath: key] }, set: { value in
            let i = index
            edit { if $0.filters.indices.contains(i) { $0.filters[i][keyPath: key] = value } }
        })
    }

    private func slider(_ title: String, value: Double, range: ClosedRange<Double>, step: Double, format: String,
                        display: Double? = nil, change: @escaping @MainActor (Double) -> Void) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(verbatim: String(format: format, display ?? value)).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { min(range.upperBound, max(range.lowerBound, value)) }, set: { change($0) }),
                   in: range, step: step)
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(verbatim: String(format: format, display ?? value)))
        }
    }
}
#endif
