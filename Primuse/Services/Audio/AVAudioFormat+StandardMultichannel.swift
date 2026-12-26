import AVFoundation

extension AVAudioFormat {
    /// Creates a standard non-interleaved 32-bit float PCM format for any positive channel count.
    ///
    /// `AVAudioFormat(standardFormatWithSampleRate:channels:)` returns `nil` whenever `channels > 2`
    /// because AVFoundation requires an explicit `AVAudioChannelLayout` for multichannel audio.
    static func standardFloatPCM(
        sampleRate: Double,
        channels: AVAudioChannelCount,
        channelLayout: AVAudioChannelLayout? = nil
    ) -> AVAudioFormat? {
        guard sampleRate.isFinite, sampleRate > 0, channels > 0 else { return nil }
        if channels <= 2 {
            return AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)
        }
        if let channelLayout, channelLayout.channelCount == channels {
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                interleaved: false,
                channelLayout: channelLayout
            )
        }
        guard let fallbackLayout = defaultMultichannelLayout(channels: channels) else { return nil }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            interleaved: false,
            channelLayout: fallbackLayout
        )
    }

    private static func defaultMultichannelLayout(channels: AVAudioChannelCount) -> AVAudioChannelLayout? {
        let tag: AudioChannelLayoutTag
        switch channels {
        case 3: tag = kAudioChannelLayoutTag_MPEG_3_0_A
        case 4: tag = kAudioChannelLayoutTag_Quadraphonic
        case 5: tag = kAudioChannelLayoutTag_MPEG_5_0_A
        case 6: tag = kAudioChannelLayoutTag_MPEG_5_1_A
        case 7: tag = kAudioChannelLayoutTag_WAVE_6_1
        case 8: tag = kAudioChannelLayoutTag_MPEG_7_1_A
        default:
            guard channels <= UInt32(UInt16.max) else { return nil }
            tag = kAudioChannelLayoutTag_DiscreteInOrder | channels
        }
        return AVAudioChannelLayout(layoutTag: tag)
    }
}
