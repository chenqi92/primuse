#if os(tvOS)
import Foundation
import PrimuseKit

struct TVPlaybackAudioInfo: Equatable {
    enum Tier: Equatable {
        case highResolution, cd, lossless, standard, dsd, dts, appleMusic, unknown

        var title: String {
            switch self {
            case .highResolution: "HI-RES"
            case .cd: PMString("ext.tv.audio.cd")
            case .lossless: AudioQuality.lossless.displayName
            case .standard: PMString("ext.tv.audio.standard")
            case .dsd: "DSD"
            case .dts: "DTS"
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

    @MainActor init(playing: TVNowPlaying, store: TVStore) {
        self.init(playing: playing, song: store.library.song(id: playing.songID), decoded: store.engine.decodedAudioInfo)
    }

    init(playing: TVNowPlaying, song: Song?, decoded: TVDecodedAudioInfo? = nil) {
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
        let name = track?.detailedFormatName ?? fallback
        format = decoded?.formatName(name) ?? name
        let hz = playing.sampleRate * 1_000
        sampleRate = track?.sampleRate.flatMap { $0 > 0 ? $0 : nil }
            ?? (hz.isFinite && hz > 0 ? Int(exactly: hz.rounded()) : nil)
        bitRate = track?.bitRate.flatMap { $0 > 0 ? $0 : nil } ?? (playing.bitrate > 0 ? playing.bitrate : nil)
        // DTS-CD 的 PCM 位深来自载体，不能用它判断压缩音轨的位深和音质。
        let isDTS = decoded?.isDTS ?? (codec == .dts)
        bitDepth = isDTS ? nil : track?.qualityBitDepth.flatMap { $0 > 0 ? $0 : nil }
        depthDetail = isDTS ? nil : track?.formattedBitDepthDetail
        fileSize = track.flatMap { $0.fileSize > 0 ? $0.fileSize : nil }
        tier = isDTS ? .dts : Self.classify(codec, depth: bitDepth, rate: sampleRate, kbps: bitRate)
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
        return tier == .unknown || tier == .dts ? detail : tier.title + " · " + detail
    }
}
#endif
