#if os(tvOS)
import AVFoundation
import Observation
import PrimuseKit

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
    private var snapshots: [TVSoundSnapshot]
    private var auditioning = false
    private(set) var outputID = ""
    private(set) var outputName = ""

    init(defaults: UserDefaults = .standard, control: TVDSPControl = .shared) {
        self.defaults = defaults
        self.control = control
        snapshots = defaults.data(forKey: Self.snapshotKey).flatMap {
            try? JSONDecoder().decode([TVSoundSnapshot].self, from: $0)
        }?.filter { $0.profile.isValid } ?? []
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
    private static let snapshotKey = "primuse.tv.dsp.snapshots.v1"

    func refreshOutput() {
        let output = AVAudioSession.sharedInstance().currentRoute.outputs.first
        setOutput(id: output?.uid ?? "", name: output?.portName ?? "")
    }

    func setOutput(id: String, name: String) {
        let changed = outputID != id
        outputID = id
        outputName = name
        if changed || !auditioning { endAudition() }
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
        if profile.stacked { return profile.graphic.localizedName + " + PEQ" }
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
        endAudition()
    }

    var requiresProcessing: Bool { auditioning || profile.enabled }
    var displayRate: Double { control.displayRate }
    var scope: TVSoundSnapshot.Scope { .init(output: outputID, speaker: route.activeID) }
    var savedTunings: [TVSoundSnapshot] { snapshots.filter { $0.scope == scope } }

    func audition(_ value: TVSoundProfile, matching reference: TVSoundProfile?) {
        guard value.isValid, reference?.isValid != false else { return }
        auditioning = true
        control.publish(value, matching: reference)
    }

    func endAudition() {
        auditioning = false
        control.publish(profile)
    }

    @discardableResult
    func saveTuning(name: String, profile: TVSoundProfile) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard profile.isValid, !name.isEmpty, name.count <= 48, savedTunings.count < TVSoundSnapshot.limit,
              !savedTunings.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else { return false }
        snapshots.insert(.init(scope: scope, name: name, profile: profile), at: 0)
        saveSnapshots()
        return true
    }

    func removeTuning(_ id: UUID) {
        let current = scope
        snapshots.removeAll { $0.scope == current && $0.id == id }
        saveSnapshots()
    }

    private func saveSnapshots() {
        if let data = try? JSONEncoder().encode(snapshots) { defaults.set(data, forKey: Self.snapshotKey) }
    }
}
#endif
