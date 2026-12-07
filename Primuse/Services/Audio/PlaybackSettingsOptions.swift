import Foundation
import PrimuseKit

enum AudioOutputMode: String, Codable, Sendable, CaseIterable {
    case highFidelity
    case effects

    var displayName: String {
        switch self {
        case .highFidelity: String(localized: "output_mode_high_fidelity")
        case .effects: String(localized: "output_mode_effects")
        }
    }

    /// What high-fidelity direct bypasses, then the hardware it takes to hear
    /// the difference at all. Shown before the mode is switched on and under
    /// the picker while it is on.
    static var highFidelityExplanation: String {
        String(localized: "output_mode_high_fidelity_desc")
            + "\n\n"
            + String(localized: "output_mode_high_fidelity_hardware_note")
    }
}

enum DSDPlaybackMode: String, Codable, Sendable, CaseIterable {
    case automatic
    case pcm
    case dop

    var displayName: String {
        switch self {
        case .automatic: String(localized: "dsd_mode_auto")
        case .pcm: String(localized: "dsd_mode_pcm")
        case .dop: String(localized: "dsd_mode_dop")
        }
    }
}

extension ReplayGainMode {
    var displayName: String {
        switch self {
        case .automatic: String(localized: "rg_mode_automatic")
        case .track: String(localized: "rg_mode_track")
        case .album: String(localized: "rg_mode_album")
        }
    }
}

enum CrossfadeMode: String, Codable, Sendable, CaseIterable {
    case fixed
    case smart

    var displayName: String {
        switch self {
        case .fixed: String(localized: "crossfade_mode_fixed")
        case .smart: String(localized: "crossfade_mode_smart")
        }
    }
}

/// 传输音质选项的本地化标题。枚举本身住在 PrimuseKit(判定逻辑要能在没有
/// Xcode 的环境里跑测试)，文案留在 app 侧的 Localizable.strings 里。
extension StreamQualityPreference {
    var displayName: String {
        switch self {
        case .original: String(localized: "streaming_quality_original")
        case .kbps320: String(localized: "streaming_quality_320")
        case .kbps256: String(localized: "streaming_quality_256")
        case .kbps192: String(localized: "streaming_quality_192")
        case .kbps128: String(localized: "streaming_quality_128")
        }
    }
}
