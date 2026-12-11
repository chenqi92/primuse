import Foundation

/// 有剧本声音标签时角色要过的门槛：这一段有没有鼓、吉他、合成器。
public struct ImmersiveTheaterRoleGates: Equatable, Sendable {
    public var drums: Bool
    public var guitar: Bool
    public var synth: Bool

    public init(drums: Bool, guitar: Bool, synth: Bool) {
        self.drums = drums
        self.guitar = guitar
        self.synth = synth
    }
}

extension ImmersiveTheaterRoles {
    /// 角色分工。没有门槛（没剧本，或者识别不可用）时就是原来的实时规则：
    /// - 小黑打鼓：器乐段、快歌、像摇滚（够快、够响、拍子稳、镲片多）或高潮；
    /// - 阿酒放光：电子味重或高潮；
    /// - 猿音弹空气吉他：器乐段；
    /// - 小火驴：慢歌、漂浮或者伤感温柔又不响时躺着，快歌或快的高潮拉磨，其余当节拍器。
    ///
    /// 有门槛时：这一段没有鼓，小黑就不打鼓（高潮也一样）；没有吉他就不弹空气吉他；有合成器阿酒也放光。
    static func resolve(
        for state: ImmersiveTheaterState,
        highBand: Double,
        electronic: Bool,
        gates: ImmersiveTheaterRoleGates? = nil
    ) -> ImmersiveTheaterRoles {
        var roles = ImmersiveTheaterRoles()
        let paused = state.playback != .playing
        let rock = state.beatsPerMinute >= 120 && state.intensity > 0.5 && state.stability > 0.5 && highBand > 0.4
        roles.drum = !paused
            && (state.timbre == .instrumental || state.groove == .fast || rock || state.arc == .climax)
            && (gates?.drums ?? true)
        roles.cast = !paused && (electronic || gates?.synth == true || state.arc == .climax)
        roles.airGuitar = state.timbre == .instrumental && (gates?.guitar ?? true)
        let calm = state.groove == .slow || state.groove == .float
            || ((state.mood == .sad || state.mood == .tender) && state.intensity < 0.4)
        if calm, state.arc != .climax {
            roles.donkey = .lie
        } else if state.groove == .fast || (state.arc == .climax && state.beatsPerMinute >= 110) {
            roles.donkey = .mill
        } else {
            roles.donkey = .metronome
        }
        return roles
    }
}
