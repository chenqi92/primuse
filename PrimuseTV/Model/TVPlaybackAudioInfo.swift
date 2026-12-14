#if os(tvOS)
import Foundation
import PrimuseKit

struct TVPlaybackAudioInfo: Equatable {
    enum Tier: Equatable {
        case highResolution, cd, lossless, standard, dsd, appleMusic, unknown

        var title: String {
            switch self {
            case .highResolution: "HI-RES"
            case .cd: PMString("ext.tv.audio.cd")
            case .lossless: AudioQuality.lossless.displayName
            case .standard: PMString("ext.tv.audio.standard")
            case .dsd: "DSD"
            case .appleMusic: "Apple Music"
            case .unknown: String(localized: "audio_quality_label")
            }
        }
    }

    static let showsFullSpecsKey = "primuse.tv.player.showsFullAudioSpecs"
    let tier: Tier
    let format: String?
    let sampleRate: Int?
    let bitRate: Int?
    let bitDepth: Int?
    let depthDetail: String?
    let fileSize: Int64?

    init(playing: TVNowPlaying, song: Song?) {
        let track = song.flatMap { $0.id == playing.songID ? $0 : nil }
        // MusicKit 的占位 AAC 和目录提供的档位都不能说明实际播放流的规格。
        let musicKit = playing.songID.hasPrefix(TVStore.appleMusicCatalogSongID(""))
            || track?.sourceID == AppleMusicLibraryIdentity.sourceID
        if musicKit {
            tier = .appleMusic
            format = nil
            sampleRate = nil
            bitRate = nil
            bitDepth = nil
            depthDetail = nil
            fileSize = nil
            return
        }
        let raw = playing.format.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = raw.isEmpty || raw == "—" ? nil : raw
        let codec = track?.codecFormat ?? fallback.flatMap { label in
            AudioFormat.from(fileExtension: label)
                ?? AudioFormat.allCases.first { $0.displayName.caseInsensitiveCompare(label) == .orderedSame }
        }
        format = track?.detailedFormatName ?? fallback
        let hz = playing.sampleRate * 1_000
        sampleRate = track?.sampleRate.flatMap { $0 > 0 ? $0 : nil }
            ?? (hz.isFinite && hz > 0 ? Int(exactly: hz.rounded()) : nil)
        bitRate = track?.bitRate.flatMap { $0 > 0 ? $0 : nil } ?? (playing.bitrate > 0 ? playing.bitrate : nil)
        bitDepth = track?.qualityBitDepth.flatMap { $0 > 0 ? $0 : nil }
        depthDetail = track?.formattedBitDepthDetail
        fileSize = track.flatMap { $0.fileSize > 0 ? $0.fileSize : nil }
        tier = Self.classify(codec, depth: bitDepth, rate: sampleRate, kbps: bitRate)
    }

    private static func classify(_ codec: AudioFormat?, depth: Int?, rate: Int?, kbps: Int?) -> Tier {
        guard let codec else { return .unknown }
        switch codec {
        case .dsf, .dff, .sacdISO: return .dsd
        case .m4a, .mp4, .mka, .webm, .mov, .m4v: return .unknown
        default: break
        }
        guard codec.isLossless else { return .standard }
        // 播放页的金标要求有效位深。高采样率、补零、输出端升频都不能单独触发。
        if let depth, depth >= 24 { return .highResolution }
        if depth == 16 && rate == 44_100 { return .cd }
        // 旧 WAV 曲库可能只有码率。仅用作徽章线索，详情不补写未经读取的参数。
        if codec == .wav, kbps == 1_411, depth == nil || depth == 16, rate == nil || rate == 44_100 {
            return .cd
        }
        return .lossless
    }

    var sampleRateText: String? {
        guard let sampleRate else { return nil }
        if tier == .dsd, sampleRate >= 1_000_000 {
            let mhz = Double(sampleRate) / 1_000_000
            return "DSD\(Int((Double(sampleRate) / 44_100).rounded())) · \(mhz) MHz"
        }
        return OutputSampleRateTextPolicy.text(sourceSampleRate: sampleRate, outputSampleRate: nil)
    }

    func specs(outputRate: Double? = nil) -> String {
        let rate = tier == .dsd ? sampleRateText : OutputSampleRateTextPolicy.text(
            sourceSampleRate: sampleRate, outputSampleRate: outputRate
        )
        let depth = tier == .dsd ? nil : bitDepth.map { "\($0) bit" }
        let resolution = [depth, rate].compactMap { $0 }.joined(separator: " / ")
        return [format, resolution, bitRate.map { "\($0) kbps" }]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func stageText(showSpecs: Bool) -> String {
        guard showSpecs else { return tier.title }
        let detail = specs()
        if detail.isEmpty { return tier.title }
        return tier == .unknown ? detail : tier.title + " · " + detail
    }
}
#endif
