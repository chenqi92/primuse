import AVFoundation

extension AVAudioFormat {
    /// `AVAudioFormat(standardFormatWithSampleRate:channels:)` returns `nil` on
    /// Apple platforms whenever `channels > 2`. Build an explicit discrete-in-order
    /// 32-bit float non-interleaved PCM layout for multichannel hardware and sources.
    static func standardFloatPCM(
        sampleRate: Double,
        channels: AVAudioChannelCount
    ) -> AVAudioFormat? {
        guard sampleRate.isFinite, sampleRate > 0, channels > 0 else {
            return nil
        }
        if channels <= 2 {
            return AVAudioFormat(
                standardFormatWithSampleRate: sampleRate,
                channels: channels
            )
        }
        guard channels <= 64,
              let layout = AVAudioChannelLayout(
                  layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
              ) else {
            return nil
        }
        return AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channelLayout: layout
        )
    }
}
