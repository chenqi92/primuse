import Foundation
import ImageIO

/// What a successful metadata inspection actually recovered. Technical media
/// properties are deliberately separate from descriptive tags so a playable
/// file is never reported as though it contained an embedded title or artist.
public enum MetadataReadCompletionKind: String, Codable, CaseIterable, Sendable {
    case embeddedTags
    case sidecarMetadata
    case filenameInference
    case technicalProperties
    case verifiedNoMetadata
}

/// A conservative signature from the bytes that were actually read. The file
/// extension remains a hint, but a verified signature may select a more
/// appropriate metadata parser for mislabeled remote files.
public enum AudioFileSignatureKind: String, Codable, CaseIterable, Sendable {
    case unknown
    case mpegAudio
    case adtsAAC
    case adifAAC
    case flac
    case ogg
    case isoBaseMedia
    case riffWave
    case dtsInWave
    case aiff
    case asf
    case monkeyAudio
    case wavPack
    case musepack
    case trueAudio
    case tak
    case dsf
    case dff
    case dts
    case ac3
    case eac3
    case mlp
    case trueHD
    case amr
    case atrac
    case shorten
    case au
    case caf
    case qoa
    case matroska
    case rf64
    case wave64
    case realMedia
    case trackerModule

    public var parserFileExtension: String? {
        switch self {
        case .unknown: nil
        case .mpegAudio: "mp3"
        case .adtsAAC, .adifAAC: "aac"
        case .flac: "flac"
        case .ogg: "ogg"
        case .isoBaseMedia: "m4a"
        case .riffWave, .dtsInWave: "wav"
        case .aiff: "aiff"
        case .asf: "wma"
        case .monkeyAudio: "ape"
        case .wavPack: "wv"
        case .musepack: "mpc"
        case .trueAudio: "tta"
        case .tak: "tak"
        case .dsf: "dsf"
        case .dff: "dff"
        case .dts: "dts"
        case .ac3: "ac3"
        case .eac3: "eac3"
        case .mlp: "mlp"
        case .trueHD: "truehd"
        case .amr: "amr"
        case .atrac: "atrac"
        case .shorten: "shn"
        case .au: "au"
        case .caf: "caf"
        case .qoa: "qoa"
        // WebM is a Matroska profile; every reader treats the two alike.
        case .matroska: "mka"
        case .rf64: "rf64"
        case .wave64: "w64"
        case .realMedia: "ra"
        // The module family shares one signature; the declared extension
        // still names which tracker wrote it.
        case .trackerModule: nil
        }
    }
}

public enum RemoteMetadataTailStrategy: String, Codable, CaseIterable, Sendable {
    case none
    case isoBaseMedia
    case mp3ID3
    case apeV2
    case dsfOffset
    case containerID3
    /// Explicit rereads inspect a structurally validated ID3v1, ID3v2 or
    /// APEv2 footer even for tag-poor elementary streams.
    case genericEOF
}

public enum AudioFileSignaturePolicy {
    private static let asfHeader = Data([
        0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11,
        0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C,
    ])
    /// Sony Wave64 opens with the GUID form of `riff`, followed after the
    /// size by the GUID form of `wave`.
    private static let wave64RIFFGUID = Data([
        0x72, 0x69, 0x66, 0x66, 0x2E, 0x91, 0xCF, 0x11,
        0xA5, 0xD6, 0x28, 0xDB, 0x04, 0xC1, 0x00, 0x00,
    ])
    private static let wave64WAVEGUID = Data([
        0x77, 0x61, 0x76, 0x65, 0xF3, 0xAC, 0xD3, 0x11,
        0x8C, 0xD1, 0x00, 0xC0, 0x4F, 0x8E, 0xDB, 0x8A,
    ])
    private static let dtsSyncPatterns: [[UInt8]] = [
        [0x7F, 0xFE, 0x80, 0x01],
        [0xFE, 0x7F, 0x01, 0x80],
        [0x1F, 0xFF, 0xE8, 0x00],
        [0xFF, 0x1F, 0x00, 0xE8],
    ]

    public static func inspect(_ data: Data) -> AudioFileSignatureKind {
        guard !data.isEmpty else { return .unknown }
        let start = leadingAudioOffset(in: data)
        guard start < data.count else { return .unknown }
        let bytes = Data(data[start...])

        if bytes.starts(with: Data("fLaC".utf8)) { return .flac }
        if bytes.starts(with: Data("OggS".utf8)) { return .ogg }
        if bytes.starts(with: Data("DSD ".utf8)) { return .dsf }
        if bytes.starts(with: Data("FRM8".utf8)) { return .dff }
        if bytes.starts(with: Data("MAC ".utf8)) { return .monkeyAudio }
        if bytes.starts(with: Data("wvpk".utf8)) { return .wavPack }
        if bytes.starts(with: Data("MPCK".utf8))
            || bytes.starts(with: Data("MP+".utf8)) { return .musepack }
        if bytes.starts(with: Data("TTA1".utf8)) { return .trueAudio }
        if bytes.starts(with: Data("tBaK".utf8)) { return .tak }
        if bytes.starts(with: Data("ajkg".utf8)) { return .shorten }
        if bytes.starts(with: Data(".snd".utf8)) { return .au }
        if bytes.starts(with: Data("caff".utf8)) { return .caf }
        if bytes.starts(with: Data("qoaf".utf8)) { return .qoa }
        if bytes.starts(with: Data([0x1A, 0x45, 0xDF, 0xA3])) { return .matroska }
        if bytes.starts(with: Data(".RMF".utf8))
            || bytes.starts(with: Data([0x2E, 0x72, 0x61, 0xFD])) { return .realMedia }
        if bytes.count >= 40,
           bytes.prefix(16).elementsEqual(wave64RIFFGUID),
           bytes[24..<40].elementsEqual(wave64WAVEGUID) { return .wave64 }
        if bytes.count >= 12,
           (bytes.prefix(4).elementsEqual(Data("RF64".utf8))
                || bytes.prefix(4).elementsEqual(Data("BW64".utf8))),
           bytes[8..<12].elementsEqual(Data("WAVE".utf8)) { return .rf64 }
        if bytes.starts(with: Data("#!AMR".utf8)) { return .amr }
        if bytes.starts(with: Data("ADIF".utf8)) { return .adifAAC }
        if isOMAHeader(bytes) { return .atrac }
        if let mlpFamily = mlpFamilySignature(in: bytes) { return mlpFamily }
        if bytes.count >= asfHeader.count,
           bytes.prefix(asfHeader.count).elementsEqual(asfHeader) { return .asf }

        if bytes.count >= 12,
           bytes.prefix(4).elementsEqual(Data("RIFF".utf8)),
           bytes[8..<12].elementsEqual(Data("WAVE".utf8)) {
            return containsDTSSync(bytes) ? .dtsInWave : .riffWave
        }
        if bytes.count >= 12,
           bytes.prefix(4).elementsEqual(Data("FORM".utf8)),
           (bytes[8..<12].elementsEqual(Data("AIFF".utf8))
                || bytes[8..<12].elementsEqual(Data("AIFC".utf8))) {
            return .aiff
        }
        if bytes.count >= 12,
           bytes[4..<8].elementsEqual(Data("ftyp".utf8)) { return .isoBaseMedia }
        if TrackerModuleSignature.matches(bytes) { return .trackerModule }
        if startsWithDTSSync(bytes) { return .dts }
        if bytes.count >= 6, bytes[0] == 0x0B, bytes[1] == 0x77 {
            let bitstreamID = (bytes[5] >> 3) & 0x1F
            return bitstreamID > 10 ? .eac3 : .ac3
        }
        if bytes.count >= 2,
           bytes[0] == 0xFF,
           (bytes[1] & 0xF6) == 0xF0 { return .adtsAAC }
        if verifiedMPEGFrameDuration(in: bytes) != nil { return .mpegAudio }
        return .unknown
    }

    private static func leadingAudioOffset(in data: Data) -> Int {
        if let byteCount = EmbeddedTagMetadataParser.id3TagByteCount(in: data) {
            return min(byteCount, data.count)
        }
        guard data.count >= 10,
              data[0..<3].elementsEqual(Data("ea3".utf8)),
              data[3] != 0xFF,
              data[4] != 0xFF,
              data[6...9].allSatisfy({ ($0 & 0x80) == 0 }) else { return 0 }
        let payloadByteCount = (Int(data[6]) << 21)
            | (Int(data[7]) << 14)
            | (Int(data[8]) << 7)
            | Int(data[9])
        let footerByteCount = (data[5] & 0x10) != 0 ? 10 : 0
        return min(10 + payloadByteCount + footerByteCount, data.count)
    }

    private static func isOMAHeader(_ data: Data) -> Bool {
        data.count >= 6
            && data[0..<3].elementsEqual(Data("EA3".utf8))
            && data[4] == 0
            && data[5] == 96
    }

    private static func mlpFamilySignature(in data: Data) -> AudioFileSignatureKind? {
        guard data.count >= 32 else { return nil }
        let accessUnitWords = ((Int(data[0]) << 8) | Int(data[1])) & 0x0FFF
        let accessUnitByteCount = accessUnitWords * 2
        guard accessUnitByteCount >= 32, accessUnitByteCount <= data.count else { return nil }
        let sync = data[4..<8]
        if sync.elementsEqual(Data([0xF8, 0x72, 0x6F, 0xBA])) { return .trueHD }
        if sync.elementsEqual(Data([0xF8, 0x72, 0x6F, 0xBB])) { return .mlp }
        return nil
    }

    private struct MPEGFrameHeader {
        let versionBits: Int
        let layerBits: Int
        let sampleRate: Int
        let byteCount: Int

        var samplesPerFrame: Int {
            if layerBits == 3 { return 384 }
            if layerBits == 1 && versionBits != 3 { return 576 }
            return 1152
        }
    }

    /// 第一帧不一定紧贴 ID3 标签: 转码/改标签的工具经常在标签与音频之间留下
    /// 大段填充, 而 `leadingAudioOffset` 只会跳过标签自身声明的长度。4 KiB 的
    /// 搜索窗口会把这类文件误判成"不是音频", 于是一个正常的 .mp3 被标成
    /// "标签无法读取"。这里与 DTS 探测用同一个 64 KiB 口径。
    private static let mpegFrameSearchWindow = 64 * 1024

    static func verifiedMPEGFrameDuration(in data: Data, from start: Int = 0) -> TimeInterval? {
        guard start >= 0, start <= data.count - 8 else { return nil }
        let finalOffset = min(data.count - 4, start + mpegFrameSearchWindow)
        for offset in start...finalOffset {
            // 绝大多数字节在这里就被挡掉, 窗口放大不会变成逐字节解析。
            guard data[offset] == 0xFF else { continue }
            guard let first = mpegFrameHeader(in: data, at: offset) else { continue }
            let nextOffset = offset + first.byteCount
            guard let second = mpegFrameHeader(in: data, at: nextOffset),
                  second.versionBits == first.versionBits,
                  second.layerBits == first.layerBits,
                  second.sampleRate == first.sampleRate else { continue }
            return Double(first.samplesPerFrame) / Double(first.sampleRate)
        }
        return nil
    }

    private static func mpegFrameHeader(in data: Data, at offset: Int) -> MPEGFrameHeader? {
        guard offset >= 0, offset <= data.count - 4,
              data[offset] == 0xFF,
              (data[offset + 1] & 0xE0) == 0xE0 else { return nil }

        let second = data[offset + 1]
        let third = data[offset + 2]
        let versionBits = Int((second >> 3) & 0x03)
        let layerBits = Int((second >> 1) & 0x03)
        let bitRateIndex = Int((third >> 4) & 0x0F)
        let sampleRateIndex = Int((third >> 2) & 0x03)
        // Layer I 与 Layer II 同样是 MPEG 音频。只认 Layer III 会把用 .mp3
        // 扩展名保存的 Layer II 文件判成"不是 Primuse 支持的格式"。
        guard versionBits != 1,
              layerBits != 0,
              (1...14).contains(bitRateIndex),
              sampleRateIndex < 3 else { return nil }

        let isMPEG1 = versionBits == 3
        let bitRates: [Int] = switch (isMPEG1, layerBits) {
        case (true, 3): [32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448]
        case (true, 2): [32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384]
        case (true, 1): [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
        case (false, 3): [32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256]
        default: [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
        }
        let baseSampleRate = [44_100, 48_000, 32_000][sampleRateIndex]
        let sampleRate = switch versionBits {
        case 3: baseSampleRate
        case 2: baseSampleRate / 2
        case 0: baseSampleRate / 4
        default: 0
        }
        guard sampleRate > 0 else { return nil }
        let bitsPerSecond = bitRates[bitRateIndex - 1] * 1_000
        let padding = Int((third >> 1) & 0x01)
        // 每帧的采样数: Layer I 384, Layer II 恒 1152, Layer III 在 MPEG1 是
        // 1152、在 MPEG2/2.5 是 576 —— 帧长公式必须跟着分, 否则下一帧的位置
        // 算错, 连续两帧的校验就永远不成立。
        let byteCount: Int
        if layerBits == 3 {
            byteCount = (12 * bitsPerSecond / sampleRate + padding) * 4
        } else if isMPEG1 || layerBits == 2 {
            byteCount = 144 * bitsPerSecond / sampleRate + padding
        } else {
            byteCount = 72 * bitsPerSecond / sampleRate + padding
        }
        guard byteCount >= 4 else { return nil }
        return MPEGFrameHeader(
            versionBits: versionBits,
            layerBits: layerBits,
            sampleRate: sampleRate,
            byteCount: byteCount
        )
    }

    private static func containsDTSSync(_ data: Data) -> Bool {
        let limit = min(data.count, 64 * 1024)
        guard limit >= 4 else { return false }
        // Keep the same unaligned 64 KiB probe without constructing four
        // Swift Data slices at every byte of an ordinary PCM prefix.
        for pattern in dtsSyncPatterns {
            if data.range(of: Data(pattern), in: 0..<limit) != nil { return true }
        }
        return false
    }

    private static func startsWithDTSSync(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return dtsSyncPatterns.contains {
            data.prefix(4).elementsEqual($0)
        }
    }
}

/// Magic numbers of the tracker formats DUMB renders. ProTracker keeps its
/// tag at byte 1080, after the title and 31 sample headers; Scream Tracker 3
/// and Poly Tracker put theirs at 44. Composer 669 (`if`/`JN`) is too short
/// to trust and is left to its extension.
public enum TrackerModuleSignature {
    private static let proTrackerTags: Set<String> = [
        "M.K.", "M!K!", "M&K!", "FLT4", "FLT8", "4CHN", "6CHN", "8CHN",
        "CD81", "OKTA", "OCTA", "TDZ1", "TDZ2", "TDZ3", "NSMS", "LARD",
    ]
    private static let screamTracker2Tags: Set<String> = [
        "!Scream!", "BMOD2STM", "WUZAMOD!", "SWavePro",
    ]

    public static func matches(_ bytes: Data) -> Bool {
        if bytes.starts(with: Data("Extended Module: ".utf8)) { return true }
        if bytes.starts(with: Data("IMPM".utf8)) { return true }
        if bytes.starts(with: Data("OKTASONG".utf8)) { return true }
        if bytes.count >= 4, bytes.starts(with: Data("MTM".utf8)), bytes[bytes.startIndex + 3] == 0x10 {
            return true
        }
        if ascii(bytes, at: 44, count: 4) == "SCRM" || ascii(bytes, at: 44, count: 4) == "PTMF" {
            return true
        }
        if let tag = ascii(bytes, at: 20, count: 8), screamTracker2Tags.contains(tag) { return true }
        if let tag = ascii(bytes, at: 1080, count: 4) {
            if proTrackerTags.contains(tag) { return true }
            // `xxCH` / `xxCN`: FastTracker and TakeTracker channel counts.
            let digits = tag.prefix(2)
            if digits.allSatisfy(\.isNumber), tag.hasSuffix("CH") || tag.hasSuffix("CN") { return true }
        }
        return false
    }

    static func ascii(_ bytes: Data, at offset: Int, count: Int) -> String? {
        guard bytes.count >= offset + count else { return nil }
        let start = bytes.startIndex + offset
        return String(bytes: bytes[start..<(start + count)], encoding: .ascii)
    }
}

public enum RemoteMetadataInspectionPolicy {
    private static let isoBaseMediaExtensions: Set<String> = [
        "av3a", "m4a", "m4b", "mp4", "m4v", "mov", "alac",
    ]
    private static let apeExtensions: Set<String> = [
        "ape", "wv", "mpc", "mpp", "tta", "tak",
    ]
    private static let containerID3Extensions: Set<String> = [
        "dff", "aiff", "aif", "wav", "wave",
    ]

    public static func parserFileExtension(
        declaredFileExtension: String,
        signature: AudioFileSignatureKind
    ) -> String {
        signature.parserFileExtension ?? normalized(declaredFileExtension)
    }

    public static func tailStrategy(
        fileExtension: String,
        isExplicitReread: Bool
    ) -> RemoteMetadataTailStrategy {
        let ext = normalized(fileExtension)
        if isoBaseMediaExtensions.contains(ext) { return .isoBaseMedia }
        if ext == "mp3" { return .mp3ID3 }
        if apeExtensions.contains(ext) { return .apeV2 }
        if ext == "dsf" { return .dsfOffset }
        if containerID3Extensions.contains(ext) { return .containerID3 }
        return isExplicitReread ? .genericEOF : .none
    }

    private static func normalized(_ value: String) -> String {
        let ext = value.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            .lowercased()
        // Aliases of containers the parsers already know. The byte
        // signature normally resolves these too; this covers the tail
        // strategy, which is chosen before any byte has been read.
        switch ext {
        case "m4r": return "m4a"
        case "aifc": return "aiff"
        case "bwf": return "wav"
        default: return ext
        }
    }
}

/// Gates filename-derived identity and the "verified no metadata" result on
/// objective evidence that the bytes are an audio file. A readable error page
/// or cloud placeholder must never become a successful filename inference.
public enum MetadataReadEvidencePolicy {
    public static func hasVerifiedAudioFile(
        signature: AudioFileSignatureKind,
        hasTechnicalProperties: Bool
    ) -> Bool {
        signature != .unknown || hasTechnicalProperties
    }

    /// A complete read must prove that the media bytes are audio. Sidecar
    /// artwork or lyrics are deliberately excluded because they describe the
    /// library item without making an empty or placeholder media object
    /// playable.
    public static func completeReadIsUnrecognizedAudio(
        providedByteCount: Int,
        expectedFileByteCount: Int64,
        hasCompleteFileAccess: Bool,
        signature: AudioFileSignatureKind,
        hasTechnicalProperties: Bool
    ) -> Bool {
        let coveredExpectedFile = expectedFileByteCount > 0
            && Int64(providedByteCount) >= expectedFileByteCount
        guard hasCompleteFileAccess || coveredExpectedFile else { return false }
        return !hasVerifiedAudioFile(
            signature: signature,
            hasTechnicalProperties: hasTechnicalProperties
        )
    }
}

public enum MetadataResolvedTextSource: String, Codable, Sendable {
    case existing
    case embedded
    case filenameInference
    case cueSheet
    case userEdit
}

public struct MetadataResolvedText: Equatable, Sendable {
    public let value: String?
    public let source: MetadataResolvedTextSource

    public init(value: String?, source: MetadataResolvedTextSource) {
        self.value = value
        self.source = source
    }
}

/// Resolves one identity field without allowing a filename guess to replace a
/// reliable source value. Legacy rows are considered filename-derived only
/// when they equal the raw stem, equal the same conservative inference, or are
/// visibly damaged text.
public enum MetadataIdentityFallbackPolicy {
    public static func resolve(
        existing: String?,
        embedded: String?,
        filenameInference: String?,
        rawFileStem: String?,
        isCueTrack: Bool,
        userEdited: Bool
    ) -> MetadataResolvedText {
        if userEdited {
            return MetadataResolvedText(value: normalized(existing), source: .userEdit)
        }
        if isCueTrack {
            return MetadataResolvedText(value: normalized(existing), source: .cueSheet)
        }

        if let embedded = trustworthy(embedded) {
            return MetadataResolvedText(value: embedded, source: .embedded)
        }

        let current = normalized(existing)
        let inferred = trustworthy(filenameInference)
        let stem = normalized(rawFileStem)
        let currentLooksFilenameDerived = current == nil
            || equivalent(current, inferred)
            || equivalent(current, stem)
            || MediaMetadataTextRepair.isSuspicious(current)

        if currentLooksFilenameDerived, let inferred {
            return MetadataResolvedText(value: inferred, source: .filenameInference)
        }
        return MetadataResolvedText(value: current, source: .existing)
    }

    private static func trustworthy(_ value: String?) -> String? {
        guard let repaired = MediaMetadataTextRepair.repaired(value),
              !MediaMetadataTextRepair.isSuspicious(repaired) else { return nil }
        return normalized(repaired)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    private static func equivalent(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs = normalized(lhs), let rhs = normalized(rhs) else { return false }
        return lhs.compare(
            rhs,
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        ) == .orderedSame
    }
}

// MARK: - 远端文件源的内嵌封面: 不为它整首下载

/// 一首歌的内嵌封面眼下在等什么。
///
/// 远端文件源(群晖 File Station、WebDAV、SMB、FTP/SFTP、NFS、S3、网盘)读标签只读有界的
/// 首尾段。在那里没找到内嵌封面时不再整首下载, 而是按看到的情况分开:
/// - 标签区看全了(ID3 声明的长度、FLAC 的元数据块链、MP4 的 moov 都在读到的字节里):
///   文件里就是没有, 之后不再为封面读它。
/// - 标签区可能伸到窗口外：播放 FLAC 时可定位图片块并补齐缓存缺口，其他格式等完整播放缓存。
/// - 以前读到过、后来被清掉的封面: 等这首歌出现在列表、网格或播放页上时读一次首段。
public enum DeferredEmbeddedArtworkState: String, Sendable, Equatable {
    /// 没有在等: 已有封面、格式不带内嵌封面, 或者还在后台读取队列里。
    case none
    /// 露面时读一次首段(最多 `DeferredEmbeddedArtworkPolicy.displayMaximumHeadByteCount`)。
    case awaitingDisplay
    /// 有界窗口没看全，留到播放时处理。
    case awaitingPlayback
    /// 标签区看全了, 文件里没有内嵌封面。
    case checkedNone
}

public enum DeferredEmbeddedArtworkPolicy {
    /// 露面时首段先读这么多, 之后按标签自己声明的长度往后补。
    public static let displayInitialHeadByteCount = 256 * 1024
    /// 露面读取最多读到这里。FLAC 的 PICTURE 块、ID3 的 APIC 排在文件开头, fast-start 的
    /// MP4 把 covr 放在开头的 moov 里, 常见的封面都在这个范围内。
    public static let displayMaximumHeadByteCount = 2 * 1024 * 1024
    /// 露面读取同时最多几首。
    public static let displayReadConcurrency = 2

    public static func state(
        hasCover: Bool,
        formatSupportsEmbeddedArtwork: Bool,
        awaitingDisplay: Bool,
        awaitingPlayback: Bool,
        artworkInspectionClosed: Bool
    ) -> DeferredEmbeddedArtworkState {
        guard !hasCover, formatSupportsEmbeddedArtwork else { return .none }
        // 两边都记着时以「等播放」为准: 那是更晚、看得更多的一次读取得出的。
        if awaitingPlayback { return .awaitingPlayback }
        if awaitingDisplay { return .awaitingDisplay }
        return artworkInspectionClosed ? .checkedNone : .none
    }

    /// 这首歌露面时要不要读一次首段。同一次启动里读过(不论结果)就不再读, 滑来滑去不会重复。
    public static func readsOnDisplay(
        state: DeferredEmbeddedArtworkState,
        sourceReadsFiles: Bool,
        isCueTrack: Bool,
        isStreamDescriptor: Bool,
        attemptedThisSession: Bool,
        alreadyReading: Bool
    ) -> Bool {
        state == .awaitingDisplay
            && sourceReadsFiles
            && !isCueTrack
            && !isStreamDescriptor
            && !attemptedThisSession
            && !alreadyReading
    }

    /// 露面读取不是用户点下去的操作: 计流量的网络、低电量模式、设备发热、用户暂停了自动读取
    /// 时都不读, 封面照样等播放时补。
    public static func displayReadAllowed(
        onUnmeteredNetwork: Bool,
        lowPowerMode: Bool,
        thermalStateIsSeriousOrCritical: Bool,
        automaticReadingPaused: Bool
    ) -> Bool {
        onUnmeteredNetwork
            && !lowPowerMode
            && !thermalStateIsSeriousOrCritical
            && !automaticReadingPaused
    }

    /// 歌进了播放缓存时要不要从缓存文件里取封面。看全了没有的不再看。
    public static func extractsFromPlaybackCache(state: DeferredEmbeddedArtworkState) -> Bool {
        state == .awaitingDisplay || state == .awaitingPlayback
    }

    /// 有界读取后没找到封面, 这次看到的够不够下「没有」的结论。
    /// - Parameters:
    ///   - readsCompleteFile: 读的是整个文件(本机文件、播放缓存)。
    ///   - containerMetadataComplete: MP4 一类的 moov 整个读到了。
    ///   - headTagStructureComplete: 见 `headTagStructureComplete(...)`。
    ///   - tailUnreadable: 这种格式要看尾部, 而尾部没读成(服务器不认 Range、读失败)。
    public static func stateAfterBoundedMiss(
        readsCompleteFile: Bool,
        containerMetadataComplete: Bool,
        headTagStructureComplete: Bool,
        tailUnreadable: Bool
    ) -> DeferredEmbeddedArtworkState {
        if readsCompleteFile || containerMetadataComplete { return .checkedNone }
        if tailUnreadable { return .awaitingPlayback }
        return headTagStructureComplete ? .checkedNone : .awaitingPlayback
    }

    /// 文件开头的标签区是不是整个在读到的字节里。
    /// - Parameters:
    ///   - hasDeclaredStructure: 这种格式的标签自带长度声明(MP3 的 ID3、FLAC 的块链、
    ///     Ogg 的页、WMA 的 header)。没有声明可核对的格式不下结论。
    ///   - parserWantsMoreBytes: 按声明还要往后补。
    ///   - byteLimit: 这次读取的上限。读满了上限、文件又比上限长, 是被上限截住的, 不算看全。
    public static func headTagStructureComplete(
        hasDeclaredStructure: Bool,
        parserWantsMoreBytes: Bool,
        inspectedByteCount: Int,
        fileSize: Int64,
        byteLimit: Int
    ) -> Bool {
        guard hasDeclaredStructure, !parserWantsMoreBytes else { return false }
        if fileSize > 0, Int64(inspectedByteCount) >= fileSize { return true }
        return inspectedByteCount < byteLimit
    }

    // MARK: 手动重读什么时候整首读

    public enum CompleteFileReadReason: String, Sendable, Equatable {
        /// 有界读取和按文件大小的估算都给不出时长。
        case durationUnavailable
        /// 认不出是什么音频, 有界读取也没拿到任何技术信息。
        case unrecognizedAudio
        /// 只有解码器认得的格式(本机文件才为它整读)。
        case decoderOnlyFormat
        /// 封面不在有界窗口里(本机文件才为它整读)。
        case artworkOutsideBoundedWindows
    }

    /// 手动重读(以及播放时那次单曲读取)在有界读取之后还要不要整首读一遍。
    ///
    /// 本机文件整读一遍没有网络代价, 照旧拿解码器给的准确值。远端源只在时长怎么都拿不到、
    /// 或者认不出是什么音频时才整首下载: 缺封面不算(封面等露面或播放时补), DTS 这类
    /// 只有解码器认得的格式按核心码率和文件大小估时长, 播放时解码器再校正。
    public static func completeFileReadReason(
        isExplicitReread: Bool,
        readsLocalFileDirectly: Bool,
        requiresDecoder: Bool,
        signatureUnknown: Bool,
        hasTechnicalProperties: Bool,
        durationMissingFromBoundedTags: Bool,
        durationMissingAfterEstimates: Bool,
        boundedReadMissedArtwork: Bool,
        containerMetadataComplete: Bool
    ) -> CompleteFileReadReason? {
        guard isExplicitReread else { return nil }
        if readsLocalFileDirectly {
            if requiresDecoder { return .decoderOnlyFormat }
            if signatureUnknown { return .unrecognizedAudio }
            if durationMissingFromBoundedTags { return .durationUnavailable }
            if boundedReadMissedArtwork && !containerMetadataComplete {
                return .artworkOutsideBoundedWindows
            }
            return nil
        }
        if durationMissingAfterEstimates { return .durationUnavailable }
        if signatureUnknown && !hasTechnicalProperties { return .unrecognizedAudio }
        return nil
    }

    /// 服务器不认 Range 时, 首段以外的读取只能整首下载再切。手动重读只在尾部真有要的标签
    /// 时才这样做(时长、首段里没有的标题或艺人); 只为尾部可能有的封面不整首下载。
    public static func tailAllowsCompleteFileFallback(
        isExplicitReread: Bool,
        durationMissing: Bool,
        artistNeedsTail: Bool,
        headHasTitle: Bool
    ) -> Bool {
        isExplicitReread && (durationMissing || artistNeedsTail || !headHasTitle)
    }
}

// MARK: - 歌旁边的同名图片先用

/// 扫描时在歌旁边找到的同名图片(`歌名.jpg`、`歌名-cover.png`)是专门给这首歌配的, 有它就用它,
/// 读到的内嵌封面不顶替它。文件夹封面(cover、folder、front…)不算: 常是播放器自动生成的
/// 小图, 或一个混合文件夹里只有一张, 仍然只在没有内嵌封面时补上。
public enum SourceImageCoverPrecedencePolicy {
    /// 当有声书内嵌封面只是小缩略图（短边低于该像素阈值，如喜马拉雅/PT 常见 300×300），
    /// 而书籍目录旁已有高清 `cover.jpg` 时，优先保留或采用高清目录封面。
    public static let minimumHighResolutionShortSide = 480

    public static func isSongNamedImage(_ reference: String?, songFilePath: String) -> Bool {
        guard let reference = reference?.trimmingCharacters(in: .whitespacesAndNewlines),
              reference.hasPrefix("/"),
              !reference.contains("://") else { return false }
        let image = reference as NSString
        guard PrimuseConstants.supportedCoverExtensions.contains(image.pathExtension.lowercased()) else {
            return false
        }
        let song = songFilePath as NSString
        guard image.deletingLastPathComponent == song.deletingLastPathComponent else { return false }
        let songStem = (song.lastPathComponent as NSString).deletingPathExtension.lowercased()
        let imageStem = (image.lastPathComponent as NSString).deletingPathExtension.lowercased()
        guard !songStem.isEmpty else { return false }
        return imageStem == songStem || imageStem == songStem + "-cover"
    }

    /// 重扫到没变过的文件时, 已经从文件里读出的内嵌封面不让位给文件夹封面: 首次读标签就是内嵌优先,
    /// 重扫换掉的话同一首歌第二次扫描会变成混合文件夹里那张不相干的图, 而且不会再读回来。
    /// 同名图片照旧先用; CUE 分轨和有声书本来就以文件夹里的图为准, 不在此列。
    public static func keepsEmbeddedCover(of song: Song, over listed: String?) -> Bool {
        guard StoredArtworkOrigin.resolve(song.coverArtFileName) == .embedded, !song.isCueTrack,
              !isSongNamedImage(listed, songFilePath: song.filePath) else { return false }
        return SpokenWordContentPolicy.classify(filePath: song.filePath, genre: song.genre) == .music
    }

    /// 远程回填读到内嵌封面时，是否继续保留扫描记录的源目录封面引用：
    /// 1. 同名图片一律保留；
    /// 2. 有声书已指向非通用目录封面（如书籍目录里的 `cover.jpg`），且内嵌图短边不足 480 px 时保留目录封面。
    public static func preservesSourceCover(
        _ reference: String?,
        songFilePath: String,
        genre: String?,
        embeddedCoverData: Data?
    ) -> Bool {
        if isSongNamedImage(reference, songFilePath: songFilePath) { return true }
        guard SpokenWordContentPolicy.classify(filePath: songFilePath, genre: genre) == .spokenWord,
              let reference = reference?.trimmingCharacters(in: .whitespacesAndNewlines),
              reference.hasPrefix("/"),
              !reference.contains("://"),
              PrimuseConstants.supportedCoverExtensions.contains((reference as NSString).pathExtension.lowercased()),
              !SourceArtworkPolicy.shouldIgnoreGenericFolderCover(ref: reference, filePath: songFilePath),
              let embeddedShort = shortPixelSide(of: embeddedCoverData),
              embeddedShort > 0,
              embeddedShort < minimumHighResolutionShortSide else {
            return false
        }
        return true
    }

    /// 本地或已加载两份图片字节时，判断目录封面是否明显比内嵌封面清晰（目录短边 >= 480 px 且 >= 内嵌短边 1.5 倍）。
    public static func prefersFolderCoverOverEmbedded(embeddedData: Data?, folderData: Data?) -> Bool {
        guard let folderShort = shortPixelSide(of: folderData),
              folderShort >= minimumHighResolutionShortSide else { return false }
        guard let embeddedShort = shortPixelSide(of: embeddedData), embeddedShort > 0 else { return true }
        return folderShort * 2 >= embeddedShort * 3
    }

    /// 只读图片头部的宽高属性，不解码像素位图。
    public static func shortPixelSide(of data: Data?) -> Int? {
        guard let data, !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        guard let width, let height, width > 0, height > 0 else { return nil }
        return min(width, height)
    }
}
