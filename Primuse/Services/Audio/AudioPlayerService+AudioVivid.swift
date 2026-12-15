import AVFoundation
import PrimuseKit

struct AV3APlaybackInfo: Equatable, Sendable {
    let source: String
    let output: String
}

extension AudioPlayerService {
    func vividRoute(for song: Song) -> AV3APlaybackRoute? {
        let original = song.codecFormat == .av3a
        guard original || song.fileFormat == .m4a || song.fileFormat == .mp4 else { return nil }
        let id = song.id
        let request = playID
        let device = equalizerService.currentOutputDevice
        var headphones = device?.kind == .headphones ||
            (device?.kind == .bluetooth && device?.playerSymbolName != "hifispeaker")
        #if os(iOS)
        let route = AVAudioSession.sharedInstance().currentRoute.outputs
        if route.contains(where: { $0.portType == .headphones }) { headphones = true }
        if route.contains(where: { $0.isSpatialAudioEnabled }) { headphones = false }
        #endif
        // Already spatialized stereo must not be positioned a second time in the environment node.
        headphones = headphones && !audioEngine.spatialAudioEnabled && !playbackSettings.spatialAudioEnabled
        return AV3APlaybackRoute(headphones: headphones) { [weak self] info in
            guard original || info.scene != nil else { return }
            let source: String
            let output: String
            if let scene = info.scene, let layout = info.output {
                source = [AudioFormat.av3a.displayName, scene, OutputSampleRateTextPolicy.text(
                    sourceSampleRate: Int(info.sampleRate), outputSampleRate: nil
                ), "\(info.bitRateKbps) kbps", "\(info.bitDepth) bit"].compactMap { $0 }.joined(separator: " · ")
                output = layout
            } else {
                source = AudioFormat.av3a.displayName
                output = "\(info.codecName.uppercased()) \(info.channelCount)ch → PCM 2.0"
            }
            Task { @MainActor in
                guard let self, self.currentSong?.id == id, self.playID == request else { return }
                self.vividPlayback = AV3APlaybackInfo(source: source, output: output)
            }
        }
    }
}
