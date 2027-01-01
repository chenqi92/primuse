import Foundation

public struct ISOBaseMediaAudioProfile: Equatable, Sendable {
    public enum Codec: String, Equatable, Sendable {
        case aac = "mp4a"
        case alac
        case ac3 = "ac-3"
        case enhancedAC3 = "ec-3"
        case applePositionalAudio = "apac"
        case unknown
    }

    public let codec: Codec
    public let codecFourCC: String
    public let channelCount: Int
    /// E-AC-3 里带着杜比全景声。
    public let carriesDolbyAtmos: Bool

    public init(codecFourCC: String, channelCount: Int, carriesDolbyAtmos: Bool = false) {
        self.codecFourCC = codecFourCC
        self.channelCount = channelCount
        self.carriesDolbyAtmos = carriesDolbyAtmos
        self.codec = Codec(rawValue: codecFourCC) ?? .unknown
    }

    /// 记进 `Song.audioCodec` 的编码。
    public var audioFormat: AudioFormat? {
        ContainerAudioCodecPolicy.codec(sampleEntry: codecFourCC, carriesDolbyAtmos: carriesDolbyAtmos)
    }

    /// Preserve encoded multichannel and spatial metadata by handing these
    /// presentations to AVPlayer instead of decoding them into Primuse's PCM
    /// effects graph. Stereo AAC/ALAC intentionally remain on the established
    /// decoder path so EQ, transitions, ReplayGain, and cache behavior do not
    /// change for ordinary M4A files.
    public var prefersSystemMediaPlayback: Bool {
        channelCount > 2
            || codec == .ac3
            || codec == .enhancedAC3
            || codec == .applePositionalAudio
    }
}
