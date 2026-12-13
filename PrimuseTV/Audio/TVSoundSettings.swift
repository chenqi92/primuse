#if os(tvOS)
import AVFoundation
import Observation
import PrimuseKit

struct TVSoundProfile: Codable, Equatable, Sendable {
    var enabled = false
    var graphic = EQPreset.flat
    var custom = EQPreset.custom(bands: EQPreset.flat.bands)
    var usesPEQ = false
    var filters = [PEQFilter(kind: .peak, frequency: 1_000, gain: 0, q: 1)]
    var trimDB: Double = 0
    var compressor = false
    var threshold: Double = -18
    var limiter = true

    var isValid: Bool {
        graphic.parametric == nil && graphic.isValid && custom.parametric == nil && custom.isValid
            && ParametricEQ(filters: filters).isValid && (-12...0).contains(trimDB)
            && (-36 ... -3).contains(threshold)
    }

    var preset: EQPreset {
        usesPEQ ? EQPreset(id: "tv.peq", name: "PEQ", bands: [], parametric: .init(filters: filters)) : graphic
    }

    mutating func select(_ preset: EQPreset) {
        guard preset.isValid, preset.parametric == nil else { return }
        graphic = preset
        usesPEQ = false
        enabled = true
    }

    mutating func setBand(_ index: Int, gain: Float) {
        guard graphic.bands.indices.contains(index), gain.isFinite else { return }
        var bands = graphic.bands
        bands[index] = min(PrimuseConstants.eqMaxGain, max(PrimuseConstants.eqMinGain, gain))
        custom = .custom(bands: bands)
        select(custom)
    }

    func renderConfiguration(sampleRate: Double) -> EQRenderConfiguration? {
        guard enabled else { return .flat }
        guard isValid,
              var config = EQRenderConfiguration.make(preset: preset, sampleRate: sampleRate, enabled: true) else { return nil }
        config.preampDB += trimDB
        return config
    }
}

/// Several systems can share the same HDMI port. The route remembers which model the
/// listener selected, while each model retains its own settings on that route.
private struct TVSpeakerRoute: Codable {
    var selected: String?
    var suspended = false
    var names: [String: String] = [:]
    var profiles: [String: TVSoundProfile] = [:]

    func model(_ id: String) -> TVSpeakerModel? {
        if let name = names[id] { return TVSpeakerModel.personal(name) }
        return TVSpeakerCatalog.byID[id]
    }

    var activeID: String? {
        guard !suspended, let selected, profiles[selected] != nil else { return nil }
        return selected
    }
}

@MainActor @Observable
final class TVSoundSettings {
    private let defaults: UserDefaults
    private let control: TVDSPControl
    private var profiles: [String: TVSoundProfile]
    private var speakers: [String: TVSpeakerRoute]
    private(set) var outputID = ""
    private(set) var outputName = ""

    init(defaults: UserDefaults = .standard, control: TVDSPControl = .shared) {
        self.defaults = defaults
        self.control = control
        profiles = defaults.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode([String: TVSoundProfile].self, from: $0)
        }?.filter { $0.value.isValid } ?? [:]
        speakers = defaults.data(forKey: Self.speakerKey).flatMap {
            try? JSONDecoder().decode([String: TVSpeakerRoute].self, from: $0)
        }?.mapValues { route in
            var validated = route
            validated.profiles = route.profiles.filter { $0.value.isValid && route.model($0.key) != nil }
            return validated
        } ?? [:]
        refreshOutput()
    }
}

extension TVSoundSettings {
    static let shared = TVSoundSettings()
    private static let key = "primuse.tv.dsp.profiles.v1"
    private static let speakerKey = "primuse.tv.dsp.speakers.v1"

    func refreshOutput() {
        let output = AVAudioSession.sharedInstance().currentRoute.outputs.first
        setOutput(id: output?.uid ?? "", name: output?.portName ?? "")
    }

    func setOutput(id: String, name: String) {
        outputID = id
        outputName = name
        control.publish(profile)
    }

    private var route: TVSpeakerRoute { speakers[outputID] ?? TVSpeakerRoute() }

    var speaker: TVSpeakerModel? { route.activeID.flatMap(route.model) }

    var savedSpeakers: [TVSpeakerModel] {
        let current = route
        return current.profiles.keys.compactMap(current.model).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    var presetName: String {
        if let preset = speaker?.kind.listeningPreset, preset.id == profile.preset.id {
            return PMString("ext.tv.speaker.tuning", preset.name)
        }
        return profile.preset.localizedName
    }

    func selectSpeaker(_ model: TVSpeakerModel?) {
        var next = route
        if let model {
            if next.profiles[model.id] == nil {
                // Start from the output's own curve, never the previous speaker's corrections.
                next.profiles[model.id] = baseProfile
                if model.kind == .custom { next.names[model.id] = model.model }
            }
            next.suspended = false
        }
        next.selected = model?.id
        speakers[outputID] = next
        saveSpeakers()
    }

    var followsOutput: Bool {
        get { !outputID.isEmpty && !route.suspended && (profiles[outputID] != nil || route.activeID != nil) }
        set {
            guard !outputID.isEmpty, newValue != followsOutput else { return }
            speakers[outputID, default: TVSpeakerRoute()].suspended = !newValue
            if newValue, route.activeID == nil, profiles[outputID] == nil {
                profiles[outputID] = baseProfile
                saveProfiles()
            }
            saveSpeakers()
        }
    }

    private var baseProfile: TVSoundProfile {
        if !route.suspended, let local = profiles[outputID] { return local }
        return profiles[""] ?? TVSoundProfile()
    }

    var profile: TVSoundProfile {
        get {
            let current = route
            return current.activeID.flatMap { current.profiles[$0] } ?? baseProfile
        }
        set {
            guard newValue.isValid else { return }
            if let id = route.activeID {
                speakers[outputID]?.profiles[id] = newValue
                saveSpeakers()
            } else {
                profiles[followsOutput ? outputID : ""] = newValue
                saveProfiles()
                control.publish(profile)
            }
        }
    }

    private func saveProfiles() {
        if let data = try? JSONEncoder().encode(profiles) { defaults.set(data, forKey: Self.key) }
    }

    private func saveSpeakers() {
        if let data = try? JSONEncoder().encode(speakers) { defaults.set(data, forKey: Self.speakerKey) }
        control.publish(profile)
    }
}
#endif
