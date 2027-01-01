import Foundation

/// 单首歌的音质等级 — 给 UI 显示 badge 用。从 Song 的 fileFormat /
/// sampleRate / bitDepth 推导, 不入库。
public enum AudioQuality: String, Sendable, CaseIterable {
    case dsd
    case hiRes
    case lossless
    case standard

    public var displayName: String {
        switch self {
        case .dsd: return "DSD"
        case .hiRes: return "Hi-Res"
        case .lossless: return PMString("audio.quality.lossless")
        case .standard: return PMString("audio.quality.standard")
        }
    }

    /// SF Symbol name 给 badge 用。
    public var symbolName: String {
        switch self {
        case .dsd: return "waveform.badge.exclamationmark"
        case .hiRes: return "waveform.badge.plus"
        case .lossless: return "waveform"
        case .standard: return "waveform.path"
        }
    }
}

extension Song {
    /// 判音质、显示编码时用的格式：M4A 这类容器读出了编码就按编码（ALAC / AAC），
    /// 否则按扩展名。
    public var codecFormat: AudioFormat {
        guard fileFormat.holdsVariousCodecs, let audioCodec else { return fileFormat }
        return audioCodec
    }

    /// 解码器要识别装在 M4A/MP4 里的 AV3A，缓存和展示仍保留原扩展名。
    public var audioDecodingFormat: AudioFormat { codecFormat == .av3a ? .av3a : fileFormat }

    /// 详情里「格式」那一栏：读出了容器里的编码时写成「ALAC (M4A)」，编码和容器都交代；
    /// 编码名里已经带着容器名(WMA Lossless、WavPack Hybrid)就只写编码。
    public var detailedFormatName: String {
        let codec = codecFormat
        let container = fileFormat.displayName
        guard codec != fileFormat else { return container }
        let name = codec.displayName
        if name.range(of: container, options: .caseInsensitive) != nil { return name }
        return "\(name) (\(container))"
    }

    /// 判音质用的位深:查出是补零的(24 bit 里只用了 16 位)按实际位数算。
    public var qualityBitDepth: Int? {
        guard let effectiveBitDepth, let bitDepth, effectiveBitDepth > 0,
              effectiveBitDepth < bitDepth else { return bitDepth }
        return effectiveBitDepth
    }

    /// 音质等级。判定规则:
    /// - DSF / DFF 文件 → .dsd
    /// - lossless format + (sampleRate >= 88.2k 或 bitDepth >= 24) → .hiRes
    /// - 其他 lossless → .lossless
    /// - 有损 (MP3/AAC/Opus 等) → .standard
    /// M4A 按 `codecFormat` 判：装的是 ALAC 才算无损。位深按 `qualityBitDepth`。
    public var audioQuality: AudioQuality {
        if fileFormat == .dsf || fileFormat == .dff || fileFormat == .sacdISO {
            return .dsd
        }
        guard codecFormat.isLossless else {
            return .standard
        }
        let highSR = (sampleRate ?? 0) >= 88_200
        let highBD = (qualityBitDepth ?? 0) >= 24
        if highSR || highBD {
            return .hiRes
        }
        return .lossless
    }

    /// 采样率的用户可读形式，例如 `44.1 kHz`。
    public var formattedSampleRate: String? {
        guard let sampleRate, sampleRate > 0 else { return nil }
        if sampleRate >= 1_000 {
            let khz = Double(sampleRate) / 1_000
            return String(format: khz.rounded() == khz ? "%.0f kHz" : "%.1f kHz", khz)
        }
        return "\(sampleRate) Hz"
    }

    /// 位深的用户可读形式，例如 `24 bit`。补零出来的写实际位数。
    public var formattedBitDepth: String? {
        guard let bitDepth = qualityBitDepth, bitDepth > 0 else { return nil }
        return "\(bitDepth) bit"
    }

    /// 详情里的位深:补零出来的写成「24 bit（实际 16 bit）」。
    public var formattedBitDepthDetail: String? {
        guard let declared = bitDepth, declared > 0 else { return nil }
        guard let actual = qualityBitDepth, actual < declared else { return "\(declared) bit" }
        return PMString("audio.bit_depth.padded", "\(declared) bit", "\(actual) bit")
    }

    /// Song.bitRate 的单位是 kbps，不要再次除以 1000。
    public var formattedBitRate: String? {
        guard let bitRate, bitRate > 0 else { return nil }
        return "\(bitRate.formatted()) kbps"
    }

    /// "96 kHz / 24 bit" 这种规格描述, NowPlaying 详情用。两者都缺返回 nil。
    public var qualitySpecText: String? {
        let parts = [formattedSampleRate, formattedBitDepth].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " / ")
    }
}

/// 播放信息里的采样率:源与实际输出不同(被重采样)时写成「44.1 → 48 kHz」,一样就只写一个值。
public enum OutputSampleRateTextPolicy {
    /// - Parameters:
    ///   - sourceSampleRate: 歌曲的采样率(Hz),不知道时为 nil / 0。
    ///   - outputSampleRate: 当前输出设备的采样率(Hz),拿不到时为 nil / 0。
    public static func text(sourceSampleRate: Int?, outputSampleRate: Double?) -> String? {
        guard let sourceSampleRate, sourceSampleRate > 0 else { return nil }
        let source = Double(sourceSampleRate)
        guard let output = outputSampleRate, output > 0, abs(output - source) >= 1 else {
            return "\(kilohertz(source)) kHz"
        }
        return "\(kilohertz(source)) → \(kilohertz(output)) kHz"
    }

    /// 44100 → "44.1",48000 → "48",88200 → "88.2"。
    static func kilohertz(_ hertz: Double) -> String {
        let khz = hertz / 1_000
        let rounded = (khz * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }
}

/// Apple TV「匹配歌曲采样率」:起播前要不要替这首歌请求 HDMI 输出采样率。
public enum OutputSampleRateRequestPolicy {
    /// Apple TV HDMI 的默认输出采样率:关掉开关、播视频时把请求改回它。
    public static let televisionDefaultSampleRate = 48_000.0

    /// 这首要请求的采样率;nil 表示不替它请求(开关关着、音乐视频、采样率未知或
    /// 不是 PCM 能用的值,比如 DSD 的 2.8 MHz)。
    public static func requestedSampleRate(
        enabled: Bool,
        sourceSampleRate: Int?,
        isVideo: Bool
    ) -> Double? {
        guard enabled, !isVideo, let sourceSampleRate else { return nil }
        let rate = Double(sourceSampleRate)
        guard rate >= DirectPCMOutputSampleRatePolicy.minimumSampleRate,
              rate <= DirectPCMOutputSampleRatePolicy.maximumSampleRate else { return nil }
        return rate
    }
}

/// 播放页标题下那行音频信息的显示档位(设置里的三档)。
public enum NowPlayingAudioInfoMode: String, CaseIterable, Sendable {
    case off
    /// 只给无损、高解析、DSD 显示;有损的歌不占这一行。
    case nonStandardOnly
    case always

    /// 这首歌要不要显示那一行。
    public func showsSummary(for quality: AudioQuality) -> Bool {
        switch self {
        case .off: false
        case .nonStandardOnly: quality != .standard
        case .always: true
        }
    }

    /// 存储值读不出来(没设过、旧版本写的别的值)时退回 `fallback`。
    public static func resolved(rawValue: String?, fallback: Self) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? fallback
    }
}

/// 播放页音频标签的外观样式。设置里按这个顺序列出;存的是原始值,旧版本读到不认得的值退回细描边。
public enum NowPlayingAudioTagStyle: String, CaseIterable, Sendable {
    /// 默认细描边小牌。
    case outlined
    /// 柔和半透明实底小牌。
    case filled
    /// 实底胶囊:圆头、底色稍实,不描边。
    case capsule
    /// 柔和渐变底:从左上往右下淡下去,带一道同样渐隐的细边。
    case gradient
    /// 无边框纯文字与图标。
    case plain

    public static func resolved(rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? .outlined
    }
}

/// 播放页音频标签分隔线右侧显示什么。
public enum NowPlayingAudioInfoDetailMode: String, CaseIterable, Sendable {
    /// 音频规格简写（例如 24/96、DSD64、AAC 256k）。
    case specs
    /// 生效中的均衡器预设名（例如 Hi-Res | 沉浸低音）；均衡器关闭或直通时不留空竖线。
    case equalizer
    /// 仅显示音质等级（完整规格仍可在轻点详情卡查看）。
    case hidden

    public static func resolved(rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? .specs
    }
}

/// 「按档位着色」打开时音频标签取哪一种颜色(界面层把它换成具体的柔和色)。关着时一律是和时间数字
/// 同一灰阶的单色。有损和服务端转码流不着色。
public enum NowPlayingAudioTagTone: String, CaseIterable, Sendable {
    case neutral
    case lossless
    case hiRes
    case dsd
    /// 杜比全景声那一枚。
    case spatial

    public static func tone(for quality: AudioQuality, isTranscoded: Bool) -> Self {
        guard !isTranscoded else { return .neutral }
        switch quality {
        case .dsd: return .dsd
        case .hiRes: return .hiRes
        case .lossless: return .lossless
        case .standard: return .neutral
        }
    }
}

/// 播放页音频标签与均衡器标签的组合策略（纯逻辑，仅使用无限制通用 SF Symbols）。
public enum NowPlayingAudioTagBadgePolicy {
    public struct Resolved: Equatable, Sendable {
        public let audioSymbol: String?
        public let audioTitle: String?
        public let audioDetail: String?
        public let separateEqualizerName: String?
        /// 单独一枚的杜比全景声标签:通用空间音频符号加文字。不标时两者都是 nil。
        public var spatialSymbol: String? = nil
        public var spatialTitle: String? = nil

        /// 档位字、规格都关掉时可以只剩一个图标。
        public var hasAudioTag: Bool { audioTitle != nil || audioDetail != nil || audioSymbol != nil }
        public var hasSpatialTag: Bool { spatialSymbol != nil || spatialTitle != nil }
    }

    /// 杜比全景声标签用的符号:系统自带、没有使用限制的通用空间音频类符号。不用杜比的标志(要杜比授权)。
    public static let spatialAudioSymbolName = "person.wave.2.fill"

    /// 波形一族:无损是波形,Hi-Res 是实心圆里的波形,DSD 是空心圆里的波形,有损与转码流是一道细波。
    public static func symbolName(for quality: AudioQuality, isTranscoded: Bool) -> String {
        if isTranscoded { return "waveform.path" }
        switch quality {
        case .dsd: return "waveform.circle"
        case .hiRes: return "waveform.circle.fill"
        case .lossless: return "waveform"
        case .standard: return "waveform.path"
        }
    }

    /// 标签按哪一档画图标、取颜色。带了 Apple Music 音质版本的曲目按它提供的档位(这类曲目的采样率、
    /// 位深是空的,按 `audioQuality` 推最高只到无损),和标签上写的档位字一致。
    public static func displayQuality(for song: Song) -> AudioQuality {
        guard let variants = song.audioVariants, !variants.isEmpty else { return song.audioQuality }
        switch variants.bestLosslessTier {
        case .highResolutionLossless: return .hiRes
        case .lossless: return .lossless
        default: return .standard
        }
    }

    /// 这首歌要不要单独标一枚杜比全景声:Apple Music 目录曲按它提供的版本,文件按读出来的编码。
    public static func showsDolbyAtmos(for song: Song, isTranscoded: Bool) -> Bool {
        if !isTranscoded, song.codecFormat == .eac3Atmos { return true }
        return showsDolbyAtmos(sourceID: song.sourceID, audioVariants: song.audioVariants, isTranscoded: isTranscoded)
    }

    /// 单独标了全景声时规格里只写 E-AC-3,同一行不写两遍全景声。
    public static func formatName(for song: Song, showsDolbyAtmos: Bool) -> String {
        showsDolbyAtmos && song.codecFormat == .eac3Atmos ? "E-AC-3" : song.codecFormat.displayName
    }

    /// 只凭提供的版本要不要标。只有 Apple Music 目录曲(由系统播放器出声,可以按全景声渲染)提供它时才标;
    /// 本机文件、服务器源就算带着这组值也不算数,它们看文件里读出来的编码(M4A 里的全景声也交给系统播放器放)。转码流也不标。
    public static func showsDolbyAtmos(sourceID: String, audioVariants: [AudioVariant]?, isTranscoded: Bool) -> Bool {
        !isTranscoded && sourceID == AppleMusicLibraryIdentity.sourceID && audioVariants?.offersDolbyAtmos == true
    }

    /// - Parameters:
    ///   - showsTier: 显示档位字(Hi-Res、无损、DSD,杜比全景声那一枚的文字)。关掉后档位字只在图标、
    ///     规格也都不显示时留着,标签不会变成一块空牌。
    ///   - dolbyAtmosLabel: 杜比全景声的文字;只在 `showsDolbyAtmos` 成立时由调用方给出,单独成一枚标签,
    ///     不再塞进规格那半截。
    public static func resolve(
        showsAudio: Bool,
        showsSymbol: Bool,
        showsTier: Bool = true,
        detailMode: NowPlayingAudioInfoDetailMode,
        showsEqualizerBadge: Bool,
        quality: AudioQuality,
        isTranscoded: Bool,
        qualityLabel: String?,
        specDetail: String?,
        dolbyAtmosLabel: String?,
        activeEqualizerName: String?
    ) -> Resolved {
        let trimmedEQ = activeEqualizerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveEQ = (trimmedEQ?.isEmpty == false) ? trimmedEQ : nil

        guard showsAudio else {
            return Resolved(
                audioSymbol: nil,
                audioTitle: nil,
                audioDetail: nil,
                separateEqualizerName: showsEqualizerBadge ? effectiveEQ : nil
            )
        }

        let resolvedDetail: String?
        let embedsEqualizerInAudioTag: Bool
        switch detailMode {
        case .specs:
            resolvedDetail = specDetail
            embedsEqualizerInAudioTag = false
        case .equalizer:
            if let effectiveEQ, qualityLabel != nil {
                resolvedDetail = effectiveEQ
                embedsEqualizerInAudioTag = true
            } else if qualityLabel != nil {
                resolvedDetail = nil
                embedsEqualizerInAudioTag = false
            } else {
                // 有损曲目或转码流没有音质等级前缀时，保留规格或直接展示 EQ，避免整个标签消失。
                resolvedDetail = effectiveEQ ?? specDetail
                embedsEqualizerInAudioTag = effectiveEQ != nil
            }
        case .hidden:
            resolvedDetail = qualityLabel == nil ? specDetail : nil
            embedsEqualizerInAudioTag = false
        }

        let hasAudio = qualityLabel != nil || resolvedDetail != nil
        let symbol = (hasAudio && showsSymbol)
            ? symbolName(for: quality, isTranscoded: isTranscoded)
            : nil
        var title = showsTier ? qualityLabel : nil
        if title == nil, resolvedDetail == nil, symbol == nil {
            title = qualityLabel
        }
        let separateEQ = (showsEqualizerBadge && !embedsEqualizerInAudioTag) ? effectiveEQ : nil
        let spatialSymbol = (dolbyAtmosLabel != nil && showsSymbol) ? spatialAudioSymbolName : nil
        let spatialTitle = (showsTier || spatialSymbol == nil) ? dolbyAtmosLabel : nil
        return Resolved(
            audioSymbol: symbol,
            audioTitle: title,
            audioDetail: resolvedDetail,
            separateEqualizerName: separateEQ,
            spatialSymbol: spatialSymbol,
            spatialTitle: spatialTitle
        )
    }
}

public struct CarPlayAudioQualityText: Equatable, Sendable {
    public let badgeLines: [String]
    public let badgeSymbol: String?
    public let tierBadgeLines: [String]
    public let tierBadgeSymbol: String?
    public let tierLabel: String?
    public let details: String
    public let sourceDetails: String?
    public let formatName: String?
    public let resolutionLines: [String]
    public let bitRateKbps: Int?
    private let compactResolution: String?
    private let isLosslessStream: Bool
    private let isDSDStream: Bool

    public var summary: String {
        (badgeLines + (bitRateKbps.map { ["\($0)k"] } ?? [])).joined(separator: " · ")
    }

    public func symbol(for action: CarPlayNowPlayingAction) -> String? {
        switch action {
        case .audioQuality: badgeSymbol
        case .audioBadge: tierBadgeSymbol
        default: nil
        }
    }

    public func lines(for action: CarPlayNowPlayingAction) -> [String] {
        let lines: [String] = switch action {
        case .audioBadge: tierBadgeLines.isEmpty ? ["—"] : tierBadgeLines
        case .audioFormat: [formatName ?? "—"]
        case .audioBitRate: bitRateKbps.map { [String($0), "kbps"] } ?? ["—"]
        case .audioResolution: resolutionLines.isEmpty ? ["—"] : resolutionLines
        default: badgeLines.isEmpty ? ["—"] : badgeLines
        }
        // 车机底栏的方形按钮很窄，分两行才能看清；右上角和弹窗仍用完整名称。
        return lines == [AudioQuality.hiRes.displayName] ? ["Hi-", "Res"] : lines
    }

    public func topRightTitle(style: CarPlayTopRightAudioInfoStyle) -> String {
        switch style {
        case .specs:
            return summary
        case .badge:
            return tierLabel ?? ""
        case .badgeAndSpecs:
            guard let tierLabel else { return "" }
            if isDSDStream {
                return compactResolution ?? tierLabel
            }
            if isLosslessStream {
                return [tierLabel, compactResolution].compactMap { $0 }.joined(separator: " · ")
            }
            let detail = bitRateKbps.map { "\($0)k" } ?? compactResolution
            return [tierLabel, detail].compactMap { $0 }.joined(separator: " · ")
        }
    }

    public init(
        song: Song, transcodePlan: SourceTranscodePlan,
        appleMusicBadge: (symbol: String?, title: String)? = nil
    ) {
        // Catalog variants do not describe the active MusicKit stream.
        guard song.sourceID != AppleMusicLibraryIdentity.sourceID else {
            badgeLines = appleMusicBadge.map { [$0.title] } ?? []
            badgeSymbol = appleMusicBadge == nil ? "waveform.badge.magnifyingglass" : appleMusicBadge?.symbol
            tierBadgeLines = badgeLines
            tierBadgeSymbol = badgeSymbol
            tierLabel = appleMusicBadge?.title
            details = appleMusicBadge.map { "Apple Music · \($0.title)" } ?? "Apple Music"
            sourceDetails = nil
            formatName = nil
            resolutionLines = []
            bitRateKbps = nil
            compactResolution = nil
            isLosslessStream = false
            isDSDStream = false
            return
        }
        let originalParts = NowPlayingAudioInfoTextPolicy.specParts(
            formatName: song.detailedFormatName, sampleRate: song.sampleRate,
            bitDepth: song.qualityBitDepth, bitRate: song.bitRate, isDSD: song.audioQuality == .dsd
        )
        let format: String
        let sampleRate: Int?
        let bitDepth: Int?
        let isDSD: Bool
        let isTranscoded: Bool
        if let stream = NowPlayingAudioInfoTextPolicy.transcodedStream(plan: transcodePlan, sourceSampleRate: song.sampleRate) {
            format = stream.formatName
            sampleRate = stream.sampleRate
            bitDepth = nil
            bitRateKbps = stream.bitRateKbps > 0 ? stream.bitRateKbps : nil
            isDSD = false
            isTranscoded = true
            details = stream.specParts.joined(separator: " · ")
            sourceDetails = originalParts.isEmpty ? nil : originalParts.joined(separator: " · ")
        } else {
            switch song.codecFormat {
            case .dsf: format = "DSF"
            case .dff: format = "DFF"
            case .sacdISO: format = "SACD"
            default: format = song.codecFormat.displayName
            }
            sampleRate = song.sampleRate
            bitDepth = song.qualityBitDepth
            bitRateKbps = song.bitRate.flatMap { $0 > 0 ? $0 : nil }
            isDSD = song.audioQuality == .dsd
            isTranscoded = false
            details = originalParts.joined(separator: " · ")
            sourceDetails = nil
        }
        let resolvedFormat = format.isEmpty || format == "—" ? nil : format
        formatName = resolvedFormat
        badgeSymbol = nil
        isDSDStream = isDSD
        isLosslessStream = !isTranscoded && (song.audioQuality == .hiRes || song.audioQuality == .lossless)
        if isTranscoded {
            let short = resolvedFormat.flatMap { $0.count <= 4 ? $0 : nil }
            tierBadgeLines = short.map { [$0] } ?? []
            tierBadgeSymbol = short == nil ? "waveform.path" : nil
            tierLabel = resolvedFormat
        } else {
            switch song.audioQuality {
            case .lossless:
                tierBadgeLines = []
                tierBadgeSymbol = NowPlayingAudioTagBadgePolicy.symbolName(for: song.audioQuality, isTranscoded: false)
                tierLabel = song.audioQuality.displayName
            case .hiRes, .dsd:
                tierBadgeLines = [song.audioQuality.displayName]
                tierBadgeSymbol = nil
                tierLabel = song.audioQuality.displayName
            case .standard:
                let short = resolvedFormat.flatMap { $0.count <= 4 ? $0 : nil }
                tierBadgeLines = short.map { [$0] } ?? []
                tierBadgeSymbol = short == nil ? "waveform.path" : nil
                tierLabel = resolvedFormat ?? song.audioQuality.displayName
            }
        }
        let rate = sampleRate.flatMap { $0 > 0 ? OutputSampleRateTextPolicy.kilohertz(Double($0)) : nil }
        let depth = bitDepth.flatMap { $0 > 0 ? String($0) : nil }
        let resolvedCompactResolution: String?
        if isDSD, let sampleRate, sampleRate >= 2_822_400 {
            let dsd = "DSD\(Int((Double(sampleRate) / 44_100).rounded()))"
            resolutionLines = [dsd]
            resolvedCompactResolution = dsd
        } else if isDSD {
            resolutionLines = []
            resolvedCompactResolution = nil
        } else {
            resolutionLines = [depth.map { $0 + "bit" }, rate.map { $0 + "kHz" }].compactMap { $0 }
            resolvedCompactResolution = rate.map { rate in depth.map { $0 + "/" + rate } ?? rate + "kHz" }
                ?? depth.map { $0 + "bit" }
        }
        compactResolution = resolvedCompactResolution
        badgeLines = [formatName, resolvedCompactResolution].compactMap { $0 }
    }
}

/// 播放页音频信息的文字:「FLAC · 24bit/96kHz · 2304kbps」,点开后是实际输出的采样率。
public enum NowPlayingAudioInfoTextPolicy {
    /// 规格段,按「格式 · 位深/采样率 · 码率」排。缺的段直接省掉;DSD 的采样率写成
    /// DSD64 这种通行叫法,1bit 不写。
    public static func specParts(
        formatName: String,
        sampleRate: Int?,
        bitDepth: Int?,
        bitRate: Int?,
        isDSD: Bool
    ) -> [String] {
        var parts: [String] = []
        let format = formatName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !format.isEmpty, format != "—" { parts.append(format) }

        let sampleRate = sampleRate.flatMap { $0 > 0 ? $0 : nil }
        if isDSD {
            if let sampleRate, sampleRate >= 2_822_400 {
                parts.append("DSD\(Int((Double(sampleRate) / 44_100).rounded()))")
            }
        } else {
            let depth = bitDepth.flatMap { $0 > 0 ? "\($0)bit" : nil }
            let rate = sampleRate.map { "\(OutputSampleRateTextPolicy.kilohertz(Double($0)))kHz" }
            let resolution = [depth, rate].compactMap { $0 }.joined(separator: "/")
            if !resolution.isEmpty { parts.append(resolution) }
        }

        if let bitRate, bitRate > 0 { parts.append("\(bitRate)kbps") }
        return parts
    }

    /// 播放页音质标签里规格那一截,要短:无损写「24/96」「16/44.1」,DSD 写「DSD64」,
    /// 有损写「AAC 256k」。只知道位深说明不了什么,不写;什么都拿不到时 nil。
    public static func tagDetail(
        formatName: String,
        sampleRate: Int?,
        bitDepth: Int?,
        bitRate: Int?,
        isDSD: Bool,
        isLossless: Bool
    ) -> String? {
        let sampleRate = sampleRate.flatMap { $0 > 0 ? $0 : nil }
        if isDSD {
            guard let sampleRate, sampleRate >= 2_822_400 else { return nil }
            return "DSD\(Int((Double(sampleRate) / 44_100).rounded()))"
        }
        if isLossless {
            guard let sampleRate else { return nil }
            let rate = OutputSampleRateTextPolicy.kilohertz(Double(sampleRate))
            if let bitDepth, bitDepth > 0 { return "\(bitDepth)/\(rate)" }
            return "\(rate)kHz"
        }
        let format = formatName.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = [
            format.isEmpty || format == "—" ? nil : format,
            bitRate.flatMap { $0 > 0 ? "\($0)k" : nil }
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// 服务端按网络策略转码后实际送来的那条流。播放页的标签和信息卡按它写,
    /// 原文件的规格降成一行附注 —— 用户看到的得是耳朵里这条流, 不是服务器上那份文件。
    public struct TranscodedStream: Equatable, Sendable {
        /// 「MP3」。
        public let formatName: String
        public let bitRateKbps: Int
        /// 转码后的采样率。MP3 最高 48 kHz, 源更高时服务端会降, 降到多少说不准, 不写。
        public let sampleRate: Int?

        public init(formatName: String, bitRateKbps: Int, sampleRate: Int?) {
            self.formatName = formatName
            self.bitRateKbps = bitRateKbps
            self.sampleRate = sampleRate
        }

        /// 标签里的规格简写:「MP3 192k」。
        public var tagDetail: String? {
            NowPlayingAudioInfoTextPolicy.tagDetail(
                formatName: formatName, sampleRate: sampleRate, bitDepth: nil,
                bitRate: bitRateKbps, isDSD: false, isLossless: false
            )
        }

        /// 信息卡里的规格段:「MP3 · 44.1kHz · 192kbps」。
        public var specParts: [String] {
            NowPlayingAudioInfoTextPolicy.specParts(
                formatName: formatName, sampleRate: sampleRate, bitDepth: nil,
                bitRate: bitRateKbps, isDSD: false
            )
        }
    }

    /// 转码产物(MP3)能保住的最高采样率。
    public static let transcodedSampleRateCeiling = 48_000

    /// 这次播放走的是服务端转码流时, 给出它的规格; 原样取流返回 nil。
    public static func transcodedStream(plan: SourceTranscodePlan, sourceSampleRate: Int?) -> TranscodedStream? {
        guard let bitRateKbps = plan.transcodedBitRateKbps, bitRateKbps > 0 else { return nil }
        let format = plan.transcodedFormat ?? .mp3
        let sampleRate = format == .opus ? 48_000
            : sourceSampleRate.flatMap { $0 > 0 && $0 <= transcodedSampleRateCeiling ? $0 : nil }
        return TranscodedStream(
            formatName: format.displayName, bitRateKbps: bitRateKbps, sampleRate: sampleRate
        )
    }

    public enum OutputMatch: Equatable, Sendable {
        /// 输出与源采样率一致。
        case matched
        /// DSD 1-bit 码流封装在 DoP 载波帧中原码直通，未重采样。
        case dopCarrier
        /// 输出被重采样到别的采样率。
        case resampled
        /// 输出采样率由当前无线或内置设备固定决定,应用无法改写。
        case systemManaged
        /// 不知道源的采样率,只能报输出。
        case sourceUnknown
    }

    public struct OutputDescription: Equatable, Sendable {
        /// 「48kHz」。
        public let rateText: String
        public let match: OutputMatch
    }

    /// 实际输出的采样率与源比较的结果。拿不到输出值时 nil(不给展开那一行)。
    public static func output(
        sourceSampleRate: Int?,
        outputSampleRate: Double?,
        outputRateIsSystemManaged: Bool = false,
        isDSDCarrier: Bool = false
    ) -> OutputDescription? {
        guard let output = outputSampleRate, output.isFinite, output > 0 else { return nil }
        let rateText = "\(OutputSampleRateTextPolicy.kilohertz(output))kHz"
        if isDSDCarrier {
            return OutputDescription(rateText: rateText, match: .dopCarrier)
        }
        guard let source = sourceSampleRate, source > 0 else {
            return OutputDescription(rateText: rateText, match: .sourceUnknown)
        }
        let match: OutputMatch
        if abs(output - Double(source)) < 1 {
            match = .matched
        } else {
            match = outputRateIsSystemManaged ? .systemManaged : .resampled
        }
        return OutputDescription(rateText: rateText, match: match)
    }

    /// Mac 播放页歌名上方那一行音频规格;服务端转码时按实际收到的转码流写格式、码率与采样率。
    public static func macSpecParts(
        formatName: String,
        formattedBitRate: String?,
        sourceSampleRate: Int?,
        formattedBitDepth: String?,
        outputSampleRate: Double?,
        transcodePlan: SourceTranscodePlan = .original
    ) -> [String] {
        var parts: [String] = []
        if let stream = transcodedStream(plan: transcodePlan, sourceSampleRate: sourceSampleRate) {
            parts.append(stream.formatName)
            parts.append("\(stream.bitRateKbps) kbps")
            if let rate = OutputSampleRateTextPolicy.text(
                sourceSampleRate: stream.sampleRate,
                outputSampleRate: outputSampleRate
            ) {
                parts.append(rate)
            } else if let output = outputSampleRate, output.isFinite, output > 0 {
                parts.append("\(OutputSampleRateTextPolicy.kilohertz(output)) kHz")
            }
            return parts
        }
        let trimmedFormat = formatName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFormat.isEmpty {
            parts.append(trimmedFormat)
        }
        if let formattedBitRate, !formattedBitRate.isEmpty {
            parts.append(formattedBitRate)
        }
        if let rate = OutputSampleRateTextPolicy.text(
            sourceSampleRate: sourceSampleRate,
            outputSampleRate: outputSampleRate
        ) {
            parts.append(rate)
        }
        if let formattedBitDepth, !formattedBitDepth.isEmpty {
            parts.append(formattedBitDepth)
        }
        return parts
    }
}

// MARK: - 规格串

/// 把「格式 + 采样率 + 位深」拼成展示屏用的规格串,例如 "hi-res 96/24 flac"。
/// 采样率 ≥ 88.2kHz 或位深 ≥ 24 视为 Hi-Res,前面冠 "hi-res"。
public enum ImmersiveAudioSpec {
    /// - Parameter audioVariants: Apple Music 目录曲目**提供**的音质版本。有值时
    ///   追加「无损 / 高解析度无损 / 杜比全景声」档位标，并且不再按采样率去猜
    ///   hi-res —— 那两个字段对 Apple Music 曲目本来就是空的。
    public static func line(
        format: String,
        sampleRate: Int?,
        bitDepth: Int?,
        audioVariants: [AudioVariant]? = nil,
        transcodePlan: SourceTranscodePlan = .original
    ) -> String {
        if let stream = NowPlayingAudioInfoTextPolicy.transcodedStream(
            plan: transcodePlan, sourceSampleRate: sampleRate
        ) {
            return stream.tagDetail ?? stream.formatName
        }

        var parts: [String] = []

        if let sampleRate, sampleRate > 0 {
            let khz = Double(sampleRate) / 1000
            let khzText = khz.truncatingRemainder(dividingBy: 1) == 0
                ? String(Int(khz))
                : String(format: "%.1f", khz)
            if let bitDepth, bitDepth > 0 {
                parts.append("\(khzText)/\(bitDepth)")
            } else {
                parts.append("\(khzText)kHz")
            }
        }

        let trimmedFormat = format.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFormat.isEmpty, trimmedFormat != "—" {
            parts.append(trimmedFormat.lowercased())
        }

        if let audioVariants, !audioVariants.isEmpty {
            // Apple Music 曲目:档位标由曲目自己提供的版本决定,不靠采样率推。
            if let tier = audioVariants.bestLosslessTier {
                parts.append(PMString(tier.localizationKey))
            }
            if audioVariants.offersDolbyAtmos {
                parts.append(PMString(AudioVariant.dolbyAtmos.localizationKey))
            }
        } else {
            let isHiRes = (sampleRate ?? 0) >= 88_200 || (bitDepth ?? 0) >= 24
            if isHiRes {
                parts.insert("hi-res", at: 0)
            }
        }

        return parts.isEmpty ? "—" : parts.joined(separator: " ")
    }
}
