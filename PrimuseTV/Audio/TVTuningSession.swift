#if os(tvOS)
import Foundation
import Observation
import PrimuseKit

struct TVSoundSnapshot: Identifiable, Codable, Equatable {
    struct Scope: Codable, Equatable {
        let output: String
        let speaker: String?
    }

    static let limit = 12
    var id = UUID()
    let scope: Scope
    let name: String
    let profile: TVSoundProfile
}

@MainActor @Observable
final class TVTuningSession {
    let sound: TVSoundSettings
    let scope: TVSoundSnapshot.Scope
    private(set) var reference: TVSoundProfile
    private(set) var draft: TVSoundProfile
    private(set) var hearingA = false
    private(set) var matching = true
    private(set) var ended = false

    init(sound: TVSoundSettings) {
        self.sound = sound
        scope = sound.scope
        reference = sound.profile
        draft = sound.profile
    }
}

extension TVTuningSession {
    var current: TVSoundProfile { hearingA ? reference : draft }

    func edit(_ change: (inout TVSoundProfile) -> Void) {
        var value = draft
        change(&value)
        value.enabled = true
        load(value)
    }

    func load(_ value: TVSoundProfile) {
        guard value.isValid, !ended, scope == sound.scope else { return }
        draft = value
        listen(toA: false)
    }

    func listen(toA: Bool) {
        guard !ended, scope == sound.scope else { return }
        hearingA = toA
        sound.audition(current, matching: matching ? (toA ? draft : reference) : nil)
    }

    func setReference() {
        reference = draft
        listen(toA: false)
    }

    func toggleMatching() {
        matching.toggle()
        listen(toA: hearingA)
    }

    func finish(apply: Bool) {
        guard !ended else { return }
        ended = true
        guard scope == sound.scope else { return }
        if apply { sound.profile = current }
        sound.endAudition()
    }
}
#endif
