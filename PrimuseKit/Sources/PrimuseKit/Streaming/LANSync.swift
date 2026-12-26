import CryptoKit
import Darwin
import Foundation

/// Completion semantics for transfers that promise both a library snapshot and
/// its credential snapshot. A disabled iCloud credential channel is an explicit
/// skip, while LAN pairing always requires a successfully prepared bundle.
public enum SnapshotCredentialTransferOutcome: Sendable, Equatable {
    case skipped
    case succeeded
    case failed
}

public enum SnapshotTransferCompletionPolicy {
    public static func iCloudSucceeded(
        snapshotUploaded: Bool,
        credentialOutcome: SnapshotCredentialTransferOutcome
    ) -> Bool {
        snapshotUploaded && credentialOutcome != .failed
    }

    public static func canSendLAN(
        hasLibrarySnapshot: Bool,
        credentialOutcome: SnapshotCredentialTransferOutcome
    ) -> Bool {
        hasLibrarySnapshot && credentialOutcome == .succeeded
    }
}

/// A user-visible Apple TV transfer failure. The case identifies the failed
/// stage while `diagnosticCode` gives support a stable value that can be copied
/// from screenshots regardless of the device language.
public enum AppleTVTransferFailure: Error, Sendable, Equatable, LocalizedError {
    case cancelled
    case cloudUnavailable
    case snapshotMissing
    case snapshotPreparationFailed
    /// 整库快照超过一次发送的上限(64 MB)。分段直传时音乐源那一段已经到了 Apple TV,
    /// 那边可以自己扫描音乐源。
    case libraryTooLarge(songCount: Int)
    case cloudConflict
    case cloudQuotaExceeded
    case cloudUploadFailed(detail: String)
    case cloudSchemaNotDeployed(gap: CloudSchemaDeploymentPolicy.Gap)
    case sourceDataUnavailable(detail: String)
    case credentialReadFailed(
        sourceName: String,
        component: String,
        status: Int32,
        temporary: Bool
    )
    case credentialUploadFailed(detail: String)
    case invalidPairingLink
    case payloadEncodingFailed(detail: String)
    case payloadEncryptionFailed
    case localNetworkFailed(detail: String)
    case invalidTVResponse
    case tvRejected(statusCode: Int)

    public var diagnosticCode: String {
        switch self {
        case .cancelled: return "TV-CANCELLED"
        case .cloudUnavailable: return "TV-ICLOUD-UNAVAILABLE"
        case .snapshotMissing: return "TV-SNAPSHOT-MISSING"
        case .snapshotPreparationFailed: return "TV-SNAPSHOT-PREPARE"
        case .libraryTooLarge: return "TV-LIBRARY-TOO-LARGE"
        case .cloudConflict: return "TV-ICLOUD-CONFLICT"
        case .cloudQuotaExceeded: return "TV-ICLOUD-QUOTA"
        case .cloudUploadFailed: return "TV-ICLOUD-UPLOAD"
        case .cloudSchemaNotDeployed: return "TV-ICLOUD-SCHEMA"
        case .sourceDataUnavailable: return "TV-SOURCES-READ"
        case .credentialReadFailed: return "TV-CREDENTIAL-READ"
        case .credentialUploadFailed: return "TV-CREDENTIAL-UPLOAD"
        case .invalidPairingLink: return "TV-PAIRING-LINK"
        case .payloadEncodingFailed: return "TV-PAYLOAD-ENCODE"
        case .payloadEncryptionFailed: return "TV-PAYLOAD-ENCRYPT"
        case .localNetworkFailed: return "TV-LAN-CONNECTION"
        case .invalidTVResponse: return "TV-LAN-RESPONSE"
        case .tvRejected(let statusCode): return "TV-HTTP-\(statusCode)"
        }
    }

    public var errorDescription: String? { userFacingMessage }

    public var userFacingMessage: String {
        switch self {
        case .cancelled:
            return PMString("send_to_tv_error_cancelled")
        case .cloudUnavailable:
            return PMString("send_to_tv_error_cloud_unavailable")
        case .snapshotMissing:
            return PMString("send_to_tv_error_snapshot_missing")
        case .snapshotPreparationFailed:
            return PMString("send_to_tv_error_snapshot_preparation")
        case .libraryTooLarge(let songCount):
            return PMString("send_to_tv_error_library_too_large", songCount)
        case .cloudConflict:
            return PMString("send_to_tv_error_cloud_conflict")
        case .cloudQuotaExceeded:
            return PMString("send_to_tv_error_cloud_quota")
        case .cloudUploadFailed(let detail):
            return PMString("send_to_tv_error_cloud_upload", detail)
        case .cloudSchemaNotDeployed(let gap):
            return PMString("send_to_tv_error_cloud_schema", gap.name)
        case .sourceDataUnavailable(let detail):
            return PMString("send_to_tv_error_source_data", detail)
        case let .credentialReadFailed(sourceName, component, status, temporary):
            return PMString(
                temporary
                    ? "send_to_tv_error_credential_temporary"
                    : "send_to_tv_error_credential_read",
                sourceName,
                component,
                String(status)
            )
        case .credentialUploadFailed(let detail):
            return PMString("send_to_tv_error_credential_upload", detail)
        case .invalidPairingLink:
            return PMString("send_to_tv_error_pairing_link")
        case .payloadEncodingFailed(let detail):
            return PMString("send_to_tv_error_payload_encoding", detail)
        case .payloadEncryptionFailed:
            return PMString("send_to_tv_error_payload_encryption")
        case .localNetworkFailed(let detail):
            return PMString("send_to_tv_error_local_network", detail)
        case .invalidTVResponse:
            return PMString("send_to_tv_error_invalid_response")
        case .tvRejected(let statusCode):
            switch statusCode {
            case 400:
                return PMString("send_to_tv_error_tv_bad_request")
            case 403:
                return PMString("send_to_tv_error_tv_forbidden")
            case 500:
                return PMString("send_to_tv_error_tv_persistence")
            case 503:
                return PMString("send_to_tv_error_tv_not_ready")
            default:
                return PMString("send_to_tv_error_tv_status", String(statusCode))
            }
        }
    }
}

/// 局域网「扫码直传」的载荷:与 CloudKit 快照同构的整库 + 源 + 歌词 + 凭据,经
/// AES-GCM 加密后由 iPhone 直接 POST 给 Apple TV。绕开 iCloud —— 不受 Apple ID /
/// 区域 / Development·Production 环境隔离,只要两台设备在同一局域网即可。
///
/// 各 `*Gz` 字段是 gzip(zlib) 压缩后的 JSON,与 `LibrarySnapshotSync` 上传 CloudKit
/// 用的 `libraryGz`/`sourcesGz`/`lyricsGz` 是同一份字节,TV 端落盘逻辑也共用。
public struct LANSyncPayload: Codable, Sendable {
    public var version: Int
    public var libraryGz: Data?              // gzip(library-cache.json)
    public var sourcesGz: Data?              // gzip(sources.json)
    public var radioStationsGz: Data?        // gzip(radio-stations.json)
    public var lyricsGz: Data?               // gzip(歌词 blob JSON)
    public var credentials: CredentialBundle?
    /// 云端快照记录的 changeTag 与修改时刻, 只有从 CloudKit 下载的载荷才带。Apple TV
    /// 用它们判断快照有没有变、比本机上一次局域网直传是不是更新, 不必每次启动都重装。
    public var cloudChangeTag: String?
    public var cloudModifiedAt: Date?
    /// `credential-snapshot` 记录自己的 changeTag 与修改时刻:手机只推了新令牌或轮换了 refresh_token 时,
    /// `library-snapshot` 不会变,Apple TV 靠它单独核对凭据包有没有更新、以及是否比扫码直传更新。
    public var cloudCredentialsChangeTag: String?
    public var cloudCredentialsModifiedAt: Date?
    /// 扫码直传只选了「曲库」而没选「音乐源和登录信息」时置为 `true`:新版 Apple TV 据此只更新曲库与歌词,
    /// 不改本机 `sources.json`,未在电视上添加的源的歌曲直接略过;旧版 TV 忽略此键,照常合并随附的 `sourcesGz`。
    public var keepsExistingSources: Bool?
    /// 扫码直传随音乐源一起带的设置,只发给二维码声明能收设置的 Apple TV
    /// (`LANPairLink.supportsSettingsTransfer`);CloudKit 快照不带。旧版 TV 解码时忽略这个键。
    public var settings: LANSettingsBundle?
    /// 进程内直传的已解压曲库快照(通常由文件映射承载):CloudKit 下载到 Apple TV 后直接交给流式安装,
    /// 免去在内存里再压一次 gzip 又立刻解压。不参与 JSON 编解码,局域网协议保持不变。
    public var rawLibraryData: Data?

    private enum CodingKeys: String, CodingKey {
        case version, libraryGz, sourcesGz, radioStationsGz, lyricsGz, credentials
        case cloudChangeTag, cloudModifiedAt, cloudCredentialsChangeTag, cloudCredentialsModifiedAt
        case keepsExistingSources, settings
    }

    public init(version: Int = 2, libraryGz: Data? = nil, sourcesGz: Data? = nil,
                radioStationsGz: Data? = nil, lyricsGz: Data? = nil,
                credentials: CredentialBundle? = nil, settings: LANSettingsBundle? = nil,
                keepsExistingSources: Bool? = nil, rawLibraryData: Data? = nil) {
        self.version = version
        self.libraryGz = libraryGz
        self.sourcesGz = sourcesGz
        self.radioStationsGz = radioStationsGz
        self.lyricsGz = lyricsGz
        self.credentials = credentials
        self.settings = settings
        self.keepsExistingSources = keepsExistingSources
        self.rawLibraryData = rawLibraryData
    }

    public func jsonData() throws -> Data { try JSONEncoder().encode(self) }

    /// Optional fields remain decodable for compatibility with older payloads,
    /// but a new transfer is complete only when it carries both the library and
    /// the prepared credential bundle promised by LAN pairing.
    public var isCompleteForTransfer: Bool {
        sourcesGz?.isEmpty == false && SnapshotTransferCompletionPolicy.canSendLAN(
            hasLibrarySnapshot: libraryGz?.isEmpty == false,
            credentialOutcome: credentials == nil ? .failed : .succeeded
        )
    }

    public static func decode(_ data: Data) -> LANSyncPayload? {
        try? JSONDecoder().decode(LANSyncPayload.self, from: data)
    }

    /// 分段直传第一段:音乐源与凭据,不带曲库。
    public var isCompleteSourcesStage: Bool {
        sourcesGz?.isEmpty == false && credentials != nil
    }

    /// 分段直传第二段:曲库连同音乐源一起到,TV 走与整包相同的安装;凭据已在第一段落盘。
    public var isCompleteLibraryStage: Bool {
        libraryGz?.isEmpty == false && sourcesGz?.isEmpty == false
    }
}

/// 分段直传的各段,按声明顺序发送。二维码带 `v` 且不小于 2 的 Apple TV 才认这些路径;
/// 旧版 TV 只有整包的 `/config`。
public enum LANTransferStage: String, Sendable, CaseIterable, Comparable {
    case sources
    case library
    case artwork
    case finish

    public var path: String { "/v2/\(rawValue)" }

    public init?(path: String) {
        guard let stage = Self.allCases.first(where: { $0.path == path }) else { return nil }
        self = stage
    }

    private var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.order < rhs.order }
}

/// 分段直传的进度,发送界面据此显示每一段的状态。
public struct LANTransferProgress: Sendable, Equatable {
    public enum Activity: Sendable, Equatable {
        case preparing
        case sending
        /// 请求体已全部发出,在等 Apple TV 落盘后回应。
        case waitingForTV
    }

    public var stage: LANTransferStage
    public var activity: Activity
    /// 本段已发出的比例,封面段是全部批次合计;准备阶段为 nil。
    public var fraction: Double?
    /// 封面分批时的批次(从 1 开始)与总批数。
    public var batchIndex: Int?
    public var batchCount: Int?

    public init(stage: LANTransferStage, activity: Activity, fraction: Double? = nil,
                batchIndex: Int? = nil, batchCount: Int? = nil) {
        self.stage = stage
        self.activity = activity
        self.fraction = fraction
        self.batchIndex = batchIndex
        self.batchCount = batchCount
    }
}

/// Apple TV 上扫码直传的进度,二维码卡片据此显示。整包(旧版 iPhone)当作曲库这一段。
public struct LANReceiveStatus: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        /// 正在收这一段的请求体。
        case receiving
        /// 请求体已收完,正在落盘。
        case saving
        /// 这一段已落盘,在等 iPhone 发下一段。
        case saved
        case finished
        case failed
    }

    public var phase: Phase
    public var stage: LANTransferStage
    /// 当前这段已收到的比例,封面段是全部批次合计;未知时为 nil。
    public var fraction: Double?
    public var batchIndex: Int?
    public var batchCount: Int?
    /// 曲库落盘后 Apple TV 上的歌曲数。
    public var songCount: Int?
    /// iPhone 只传来音乐源时,收尾后 Apple TV 要扫描的音乐源数;整库传来时为 nil。
    public var scanningSourceCount: Int?
    /// 接收端给每个请求的递增编号,用来认出迟到的进度。
    public var requestSerial: Int

    public init(phase: Phase, stage: LANTransferStage, fraction: Double? = nil,
                batchIndex: Int? = nil, batchCount: Int? = nil, songCount: Int? = nil,
                scanningSourceCount: Int? = nil, requestSerial: Int) {
        self.phase = phase
        self.stage = stage
        self.fraction = fraction
        self.batchIndex = batchIndex
        self.batchCount = batchCount
        self.songCount = songCount
        self.scanningSourceCount = scanningSourceCount
        self.requestSerial = requestSerial
    }

    /// 接收进度从服务队列异步转到界面,可能晚于这个请求「开始落盘」甚至「已失败」才到。
    /// 同一请求的迟到进度、以及更早请求的进度都不能改写当前状态;重发的请求编号更大,照常显示。
    public func supersedes(progressSerial: Int) -> Bool {
        progressSerial < requestSerial || (progressSerial == requestSerial && phase != .receiving)
    }

    /// 已收到的比例。封面按批合计:第 3 批(共 4 批)收到一半 = 62.5%。
    public static func receivedFraction(receivedBytes: Int, totalBytes: Int,
                                        batchIndex: Int?, batchCount: Int?) -> Double? {
        guard totalBytes > 0 else { return nil }
        let current = min(1, max(0, Double(receivedBytes) / Double(totalBytes)))
        guard let batchIndex, let batchCount, batchCount > 0 else { return current }
        return min(1, (Double(batchIndex - 1) + current) / Double(batchCount))
    }
}

/// 分段直传停在哪一段。之前的段已经在 Apple TV 上落盘,可以从这一段接着发。
public struct LANStagedTransferFailure: Error, Sendable, Equatable {
    public let stage: LANTransferStage
    public let failure: AppleTVTransferFailure

    public init(stage: LANTransferStage, failure: AppleTVTransferFailure) {
        self.stage = stage
        self.failure = failure
    }
}

/// 分段直传发完了什么。
public enum LANStagedTransferOutcome: Sendable, Equatable {
    /// 音乐源、曲库与封面都已发到 Apple TV。
    case sent
    /// 曲库超出整库发送的上限,只发了音乐源(与设置);Apple TV 收尾后自己扫描音乐源建立曲库。
    case sourcesOnly(librarySongCount: Int)
}

/// 分段直传收尾那段的请求体。旧版 iPhone 发 `{}`,旧版 Apple TV 不读请求体。
public struct LANFinishRequest: Codable, Sendable, Equatable {
    /// 曲库与封面两段被跳过(曲库超出整库发送的上限),Apple TV 收尾后扫描音乐源。
    /// 只发给声明了 `LANPairLink.supportsSourcesOnlyTransfer` 的 Apple TV。
    public var scanSources: Bool
    /// 跳过的曲库有多少首,只用于日志。
    public var skippedLibrarySongCount: Int?
    /// 只勾选了「设置」(未勾选「音乐源和登录信息」)时,设置随收尾段单独带给 `v >= 5` 的 Apple TV。
    public var settings: LANSettingsBundle?

    public init(
        scanSources: Bool = false,
        skippedLibrarySongCount: Int? = nil,
        settings: LANSettingsBundle? = nil
    ) {
        self.scanSources = scanSources
        self.skippedLibrarySongCount = skippedLibrarySongCount
        self.settings = settings
    }

    private enum CodingKeys: String, CodingKey {
        case scanSources, skippedLibrarySongCount, settings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scanSources = try c.decodeIfPresent(Bool.self, forKey: .scanSources) ?? false
        skippedLibrarySongCount = try c.decodeIfPresent(Int.self, forKey: .skippedLibrarySongCount)
        settings = try c.decodeIfPresent(LANSettingsBundle.self, forKey: .settings)
    }

    public func jsonData() throws -> Data { try JSONEncoder().encode(self) }

    /// 读不懂的请求体按普通收尾处理:收尾本身不该因为附带的请求失败。
    public static func decode(_ data: Data) -> LANFinishRequest {
        (try? JSONDecoder().decode(LANFinishRequest.self, from: data)) ?? LANFinishRequest()
    }

    private static let disallowedStageFields: Set<String> = [
        "sourcesGz", "libraryGz", "radioStationsGz", "lyricsGz",
        "credentials", "customAssets", "cachedAssets", "references",
        "provider", "accessToken", "refreshToken",
    ]

    /// 供 `TVConfigServer` 校验收尾段请求体:允许空体、`{}` 与合法收尾字段,
    /// 拒绝把其它阶段(如 `/v2/sources`、`/v2/library`、`/v2/artwork`)的密文重放到 `/v2/finish`。
    public static func decodeForTransfer(_ data: Data) -> LANFinishRequest? {
        if data.isEmpty { return LANFinishRequest() }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if object.keys.contains(where: { disallowedStageFields.contains($0) }) {
            return nil
        }
        return try? JSONDecoder().decode(LANFinishRequest.self, from: data)
    }
}

/// 手机扫码直传勾选要发送的模块(默认全选)。
public struct LANTransferSelection: Sendable, Equatable {
    public var sources: Bool
    public var library: Bool
    public var artwork: Bool
    public var settings: Bool

    public init(
        sources: Bool = true,
        library: Bool = true,
        artwork: Bool = true,
        settings: Bool = true
    ) {
        self.sources = sources
        self.library = library
        self.artwork = artwork
        self.settings = settings
    }

    /// 按这台 Apple TV 二维码声明的版本裁剪出实际生效的勾选项:
    /// - `v == 1`(旧整包):只能整包发音乐源、曲库与封面,不能拆项、也不含设置;
    /// - `v == 2`:音乐源、曲库、封面三项可独立勾选,不含设置;
    /// - `v == 3..4`:设置随音乐源第一段到达,未勾选音乐源时不带设置;
    /// - `v >= 5`:四项任意非空组合均可独立发送(仅选设置时随收尾段发出)。
    public func effective(for link: LANPairLink) -> LANTransferSelection {
        guard link.supportsStagedTransfer else {
            return LANTransferSelection(sources: true, library: true, artwork: true, settings: false)
        }
        let canSendSettings = link.supportsSettingsTransfer
            && (sources || link.supportsStandaloneSettingsTransfer)
        return LANTransferSelection(
            sources: sources,
            library: library,
            artwork: artwork,
            settings: canSendSettings && settings
        )
    }

    public func hasAnySelected(for link: LANPairLink) -> Bool {
        let resolved = effective(for: link)
        return resolved.sources || resolved.library || resolved.artwork || resolved.settings
    }

    /// 是否需要准备本地整库快照:仅勾选音乐源或设置时跳过曲库导出,大曲库也能即时发完。
    public func requiresLibrarySnapshot(for link: LANPairLink) -> Bool {
        let resolved = effective(for: link)
        return resolved.library || resolved.artwork
    }

    /// 本次生效勾选里的第一段(供中断续传判断是否已有前序阶段在 Apple TV 落盘)。
    public var firstStage: LANTransferStage {
        if sources { return .sources }
        if library { return .library }
        if artwork { return .artwork }
        return .finish
    }
}

/// 封面批次在请求头里的位置,形如 `3/6`。放在头里是为了 TV 在收请求体时就能按批显示进度。
public struct LANArtworkBatchPosition: Sendable, Equatable {
    public static let headerName = "X-Primuse-Batch"
    private static let maximumCount = 10_000

    public let index: Int
    public let count: Int

    public init?(index: Int, count: Int) {
        guard count > 0, count <= Self.maximumCount, index >= 1, index <= count else { return nil }
        self.index = index
        self.count = count
    }

    public init?(header: String?) {
        guard let parts = header?.split(separator: "/", omittingEmptySubsequences: false),
              parts.count == 2,
              let index = Int(parts[0].trimmingCharacters(in: .whitespaces)),
              let count = Int(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
        self.init(index: index, count: count)
    }

    public var headerValue: String { "\(index)/\(count)" }
}

/// 第三段的一批封面。批次大小受控,既不碰请求体上限,也让两端能按批显示进度。
public struct LANArtworkBatch: Codable, Sendable, Equatable {
    /// 用户上传的自定义封面,键是内容 ID。
    public var customAssets: [String: Data]
    /// 缓存封面,键是内容 ID。
    public var cachedAssets: [String: Data]
    /// 缓存文件名 → 内容 ID,只含本批 `cachedAssets` 里有的内容。
    public var references: [String: String]

    public init(customAssets: [String: Data] = [:], cachedAssets: [String: Data] = [:],
                references: [String: String] = [:]) {
        self.customAssets = customAssets
        self.cachedAssets = cachedAssets
        self.references = references
    }

    public var rawByteCount: Int {
        customAssets.values.reduce(0) { $0 + $1.count } + cachedAssets.values.reduce(0) { $0 + $1.count }
    }

    public func jsonData() throws -> Data { try JSONEncoder().encode(self) }

    public static func decode(_ data: Data) -> LANArtworkBatch? {
        try? JSONDecoder().decode(LANArtworkBatch.self, from: data)
    }

    /// 按原始字节切批,顺序固定(自定义封面在前,再按内容 ID)。单个超过上限的封面自成一批;
    /// 没有对应内容的引用会被丢掉,因为 TV 装不了它。
    public static func batches(
        customAssets: [String: Data],
        cachedAssets: [String: Data],
        references: [String: String],
        maximumRawBytes: Int
    ) -> [LANArtworkBatch] {
        let namesByContent = Dictionary(grouping: references, by: \.value).mapValues { $0.map(\.key) }
        var result: [LANArtworkBatch] = []
        var current = LANArtworkBatch()
        var currentBytes = 0
        func append(_ bytes: Int, _ add: (inout LANArtworkBatch) -> Void) {
            if currentBytes > 0, currentBytes + bytes > maximumRawBytes {
                result.append(current)
                current = LANArtworkBatch()
                currentBytes = 0
            }
            add(&current)
            currentBytes += bytes
        }
        for (contentID, data) in customAssets.sorted(by: { $0.key < $1.key }) {
            append(data.count) { $0.customAssets[contentID] = data }
        }
        for (contentID, data) in cachedAssets.sorted(by: { $0.key < $1.key }) {
            guard let names = namesByContent[contentID], !names.isEmpty else { continue }
            append(data.count) { batch in
                batch.cachedAssets[contentID] = data
                for name in names { batch.references[name] = contentID }
            }
        }
        if currentBytes > 0 { result.append(current) }
        return result
    }
}

/// 局域网直传的体积约束。Apple TV 接收端只收 `maximumSealedBytes` 以内的请求体,
/// 已发布的 TV 版本都是这个值,所以由 iPhone 在发送前把载荷压进来,而不是等 TV 回 400。
public enum LANTransferSizePolicy {
    public static let maximumSealedBytes = 32 * 1024 * 1024

    /// 封面是已压缩的 JPEG:曲库 JSON 里的 base64 经 deflate 后约等于原始字节,
    /// 载荷 JSON 再把 `libraryGz` 编成 base64,所以每字节封面约占 4/3 字节请求体。
    /// 超出上限时按超出量折算出更小的封面预算;已经不带封面仍超出则返回 nil。
    public static func reducedArtworkBudget(
        artworkBytes: Int,
        sealedBytes: Int,
        limit: Int = maximumSealedBytes
    ) -> Int? {
        guard sealedBytes > limit, artworkBytes > 0 else { return nil }
        let excess = sealedBytes - limit
        // 余量覆盖封面引用表和 deflate 的波动,保证一次重建通常就能装下。
        let reduction = excess * 3 / 4 + max(excess / 8, 512 * 1024)
        let reduced = artworkBytes - reduction
        return reduced < 1024 * 1024 ? 0 : reduced
    }
}

/// 扫码配对的端点 + 一次性密钥。二维码内容形如
/// `primuse://pair?host=192.168.1.50&port=54321&k=<base64url 32B>&code=123456`。
/// `key` 是 TV 每次展示二维码时新生成的 256-bit 随机密钥,既作 AES-GCM 对称密钥,
/// 也是「只有扫到这张码的人才有」的鉴权凭证 —— 解不开即拒。
public struct LANPairLink: Sendable, Equatable {
    public var host: String
    public var port: Int
    public var key: Data        // 32 bytes
    public var pairCode: String // 6 digits shown on both devices
    /// 1 = 只收整包 `/config`;2 = 还收分段的 `LANTransferStage` 路径;3 = 第一段还认
    /// `LANSyncPayload.settings`;4 = 收尾段还认 `LANFinishRequest.scanSources`;5 = 收尾段还认
    /// `LANFinishRequest.settings` 且曲库段认 `keepsExistingSources`。旧二维码不带 `v`,
    /// 按 1 处理。已发布的 iPhone 一直按 `>= 2` / `>= 3` 判断,所以升版本不影响它们照常发送。
    public var protocolVersion: Int

    public static let stagedProtocolVersion = 2
    public static let settingsProtocolVersion = 3
    public static let sourcesOnlyProtocolVersion = 4
    public static let standaloneSettingsProtocolVersion = 5
    /// 6 = AES-GCM 绑定请求路径、批号与请求序号(AAD)并由 TV 过滤重放 nonce。
    public static let authenticatedProtocolVersion = 6
    /// Apple TV 二维码当前声明的版本。
    public static let currentProtocolVersion = authenticatedProtocolVersion

    public init(host: String, port: Int, key: Data, pairCode: String = LANPairLink.randomPairCode(),
                protocolVersion: Int = 1) {
        self.host = Self.normalizedLANHost(host) ?? host
        self.port = port
        self.key = key
        self.pairCode = LANPairLink.normalizedPairCode(pairCode) ?? LANPairLink.randomPairCode()
        self.protocolVersion = max(1, protocolVersion)
    }

    public var supportsStagedTransfer: Bool { protocolVersion >= Self.stagedProtocolVersion }

    /// 这台 Apple TV 能不能收设置。不能的(旧版 TV)照常收音乐源、曲库与封面。
    public var supportsSettingsTransfer: Bool { protocolVersion >= Self.settingsProtocolVersion }

    /// 曲库超出整库发送的上限时,这台 Apple TV 能不能只收音乐源、收尾后自己扫描。
    /// 不能的(旧版 TV)不认收尾请求体,iPhone 照旧报曲库太大。
    public var supportsSourcesOnlyTransfer: Bool { protocolVersion >= Self.sourcesOnlyProtocolVersion }

    /// 不发音乐源时,这台 Apple TV 能不能在收尾段单独接收设置,并在只发曲库时保留电视现有音乐源。
    public var supportsStandaloneSettingsTransfer: Bool { protocolVersion >= Self.standaloneSettingsProtocolVersion }

    /// 这台 Apple TV 是否要求把路径、批次与序号放进 AES-GCM AAD 防跨路由重放。
    public var supportsAuthenticatedTransfer: Bool { protocolVersion >= Self.authenticatedProtocolVersion }

    /// 从扫码得到的 `primuse://pair?...` 解析。只允许私有局域网 IP、回环地址或单段 `.local` 主机名,
    /// 并校验端口范围(1...65535),防止外部恶意链接把局域网凭据或 OAuth token 传到公网主机。
    public init?(url: URL) {
        guard url.scheme == "primuse", url.host == "pair",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        func q(_ n: String) -> String? { comps.queryItems?.first { $0.name == n }?.value }
        guard let rawHost = q("host"), let host = Self.normalizedLANHost(rawHost),
              let portStr = q("port"), let port = Int(portStr), (1...65535).contains(port),
              let k = q("k"), let key = Data(base64URLEncoded: k), key.count == 32 else { return nil }
        self.host = host
        self.port = port
        self.key = key
        self.pairCode = LANPairLink.normalizedPairCode(q("code")) ?? LANPairLink.shortCode(from: key)
        self.protocolVersion = max(1, q("v").flatMap(Int.init) ?? 1)
    }

    /// 编码进二维码的字符串。
    public var qrContent: String {
        var c = URLComponents()
        c.scheme = "primuse"
        c.host = "pair"
        c.queryItems = [
            URLQueryItem(name: "host", value: host),
            URLQueryItem(name: "port", value: String(port)),
            URLQueryItem(name: "k", value: key.base64URLEncodedString()),
            URLQueryItem(name: "code", value: pairCode),
        ]
        if protocolVersion > 1 {
            c.queryItems?.append(URLQueryItem(name: "v", value: String(protocolVersion)))
        }
        return c.url?.absoluteString ?? "primuse://pair"
    }

    /// iPhone POST 配置的目标 URL(局域网明文 HTTP,载荷已 AES-GCM 加密)。
    public var configURL: URL? { endpointURL(path: "/config") }

    public func url(for stage: LANTransferStage) -> URL? {
        endpointURL(path: stage.path)
    }

    /// 经 `URLComponents` 组装局域网请求地址,并再次验证主机与端口,杜绝路径/主机注入。
    public func endpointURL(path: String) -> URL? {
        guard let validatedHost = Self.normalizedLANHost(host),
              (1...65535).contains(port),
              path.hasPrefix("/") else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        if validatedHost.contains(":") {
            components.percentEncodedHost = "[\(validatedHost)]"
        } else {
            components.host = validatedHost
        }
        components.port = port
        components.path = path
        return components.url
    }

    /// 仅接受 RFC 1918 / 链路本地 / 回环 IPv4、ULA / 链路本地 / 回环 IPv6、`localhost` 或严格单段 `.local` 主机名。
    public static func isAllowedLANHost(_ raw: String) -> Bool {
        normalizedLANHost(raw) != nil
    }

    /// 校验并返回规范化后的局域网主机字面量(去掉 IPv6 外层方括号)。不合法或非局域网地址返回 nil。
    public static func normalizedLANHost(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.count <= 255 else { return nil }
        // 拒绝任何空白、控制字符或可能改变 URL 结构的定界符。
        for scalar in raw.unicodeScalars {
            guard scalar.isASCII, scalar.value > 0x20, scalar.value < 0x7F else { return nil }
            switch scalar {
            case "/", "?", "#", "@", "\\", "%": return nil
            default: break
            }
        }
        let candidate: String
        if raw.hasPrefix("["), raw.hasSuffix("]"), raw.count > 2 {
            candidate = String(raw.dropFirst().dropLast())
            guard !candidate.contains("["), !candidate.contains("]") else { return nil }
        } else {
            guard !raw.contains("["), !raw.contains("]") else { return nil }
            candidate = raw
        }

        // 1. IPv4 字面量
        var ipv4 = in_addr()
        if inet_pton(AF_INET, candidate, &ipv4) == 1 {
            let addr = UInt32(bigEndian: ipv4.s_addr)
            guard isAllowedLANIPv4(addr) else { return nil }
            return candidate
        }

        // 2. IPv6 字面量
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, candidate, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
            guard isAllowedLANIPv6(bytes) else { return nil }
            return candidate
        }

        // 3. localhost 或严格单段 `<label>.local` mDNS 主机名
        let lower = candidate.lowercased()
        if lower == "localhost" { return "localhost" }
        guard lower.hasSuffix(".local") else { return nil }
        let label = String(lower.dropLast(".local".count))
        guard (1...63).contains(label.count),
              let first = label.first, let last = label.last,
              first != "-", last != "-",
              label.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "-" }) else {
            return nil
        }
        return candidate
    }

    private static func isAllowedLANIPv4(_ addr: UInt32) -> Bool {
        let a = (addr >> 24) & 0xFF
        let b = (addr >> 16) & 0xFF
        if a == 10 { return true }                       // 10.0.0.0/8 (RFC 1918)
        if a == 172 && (16...31).contains(b) { return true } // 172.16.0.0/12 (RFC 1918)
        if a == 192 && b == 168 { return true }          // 192.168.0.0/16 (RFC 1918)
        if a == 127 { return true }                      // 127.0.0.0/8 (loopback)
        if a == 169 && b == 254 { return true }          // 169.254.0.0/16 (link-local)
        return false
    }

    private static func isAllowedLANIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        // ::1 loopback
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
        // fe80::/10 link-local
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        // fc00::/7 ULA
        if (bytes[0] & 0xFE) == 0xFC { return true }
        // ::ffff:a.b.c.d IPv4-mapped IPv6
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            let v4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isAllowedLANIPv4(v4)
        }
        return false
    }

    public var displayPairCode: String {
        pairCode.count == 6
            ? "\(pairCode.prefix(3)) \(pairCode.suffix(3))"
            : pairCode
    }

    public static func randomPairCode() -> String {
        String(format: "%06d", Int.random(in: 0...999_999))
    }

    private static func normalizedPairCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let digits = raw.filter(\.isNumber)
        guard digits.count == 6 else { return nil }
        return String(digits)
    }

    private static func shortCode(from key: Data) -> String {
        let digest = SHA256.hash(data: key)
        let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } % 1_000_000
        return String(format: "%06d", value)
    }
}

/// AES-GCM 封装。密钥 = 32B 均匀随机,直接作 `SymmetricKey`(无需再 HKDF 派生)。
/// `combined` 形态 = nonce‖ciphertext‖tag,自带完整性校验。
public enum LANSyncCrypto {
    public static func seal(_ plaintext: Data, key: Data) -> Data? {
        guard key.count == 32 else { return nil }
        return try? AES.GCM.seal(plaintext, using: SymmetricKey(data: key)).combined
    }

    public static func seal(_ plaintext: Data, key: Data, authenticating aad: Data) -> Data? {
        guard key.count == 32 else { return nil }
        return try? AES.GCM.seal(plaintext, using: SymmetricKey(data: key), authenticating: aad).combined
    }

    public static func open(_ box: Data, key: Data) -> Data? {
        guard key.count == 32, let sealed = try? AES.GCM.SealedBox(combined: box) else { return nil }
        return try? AES.GCM.open(sealed, using: SymmetricKey(data: key))
    }

    public static func open(_ box: Data, key: Data, authenticating aad: Data) -> Data? {
        guard key.count == 32, let sealed = try? AES.GCM.SealedBox(combined: box) else { return nil }
        return try? AES.GCM.open(sealed, using: SymmetricKey(data: key), authenticating: aad)
    }

    public static func randomKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }
}

/// 局域网请求认证辅助:把 HTTP 路径、封面批次与请求序号绑定进 AES-GCM AAD,
/// 并从 `combined` 密文盒里取出 12 字节 nonce 用于单会话重放过滤。
public enum LANSyncRequestAuthentication {
    public static let sequenceHeaderName = "X-Primuse-Seq"

    public static func associatedData(
        path: String,
        batchHeader: String? = nil,
        sequence: String? = nil
    ) -> Data {
        Data("\(path)|\(batchHeader ?? "")|\(sequence ?? "")".utf8)
    }

    public static func nonce(fromCombinedBox box: Data) -> Data? {
        // AES-GCM standard combined format: 12-byte nonce + ciphertext + 16-byte tag.
        guard box.count >= 28 else { return nil }
        return Data(box.prefix(12))
    }
}

private extension Data {
    init?(base64URLEncoded s: String) {
        var str = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while str.count % 4 != 0 { str.append("=") }
        guard let d = Data(base64Encoded: str) else { return nil }
        self = d
    }

    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
