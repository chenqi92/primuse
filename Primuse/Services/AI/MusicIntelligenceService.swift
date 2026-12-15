import AVFoundation
import Foundation
import Observation
import PrimuseKit
#if os(macOS)
import Security
#endif

struct LyricAlignmentExecution {
    let document: LyricsEditorDocument
    let alignedLineCount: Int
}

struct AISemanticSearchExecution: Sendable {
    var plan: AISemanticSearchPlan
    var providerID: UUID
    var providerName: String
    var fallbackDepth: Int
}

enum AISemanticSearchOutcome: Sendable {
    case unavailable
    case success(AISemanticSearchExecution)
    case empty(providerName: String, fallbackDepth: Int)
    case failed
}

struct AILyricsTranslationExecution: Sendable {
    var translations: [String: String]
    var providerName: String
    var fallbackDepth: Int
}

/// 智能功能给出的歌词罗马音：原文 → 罗马音（只含成功的行）。
struct AILyricsRomanizationExecution: Sendable {
    var romanizedByText: [String: String]
    var providerName: String
}

struct AITagCleanupExecution: Sendable {
    var proposals: [TagCleanupProposal] = []
    /// Batches no service answered; they were skipped.
    var failedBatches = 0
    /// The first service that answered.
    var providerName: String?
    /// The built-in AI stopped taking batches partway (today's allowance
    /// used up, or the service not offered); the rest went to the
    /// listener's own service, or were skipped when there is none.
    var primuseRelayStopped = false
}

struct AISongDiscoveryExecution: Sendable {
    var suggestions: [SongDiscoverySuggestion]
    var providerName: String
}

/// Why a request about library content (new-song discovery, album/artist
/// intros) got no answer.
enum AILibraryContentFailure: Equatable, Sendable {
    /// Neither the built-in AI nor an own service can be asked.
    case notConfigured
    /// A service is there; only the permission to send content is missing.
    case needsConsent
    /// The built-in AI does not offer this feature (yet) and there is no
    /// own service to ask instead.
    case builtInNotOffered
    /// The library has nothing to base the request on.
    case noTasteProfile
    case failed(AIRecommendationFallbackReason)
}

enum AISongDiscoveryOutcome: Sendable {
    case success(AISongDiscoveryExecution)
    case failed(AILibraryContentFailure, retryAt: Date? = nil)
}

enum AILibraryInsightOutcome: Sendable {
    case success(LibraryInsightAIExchange.Answer, providerName: String)
    case failed(AILibraryContentFailure, retryAt: Date? = nil)
}

enum AIListeningMoodOutcome: Sendable {
    case success(ListeningMoodAIExchange.Answer, providerName: String)
    case failed(AILibraryContentFailure, retryAt: Date? = nil)
}

struct AIListeningIntentExecution: Sendable {
    var drafts: [ListeningIntentAIExchange.Draft]
    var providerName: String
}

enum AIListeningIntentOutcome: Sendable {
    case success(AIListeningIntentExecution)
    /// Nothing could be asked, or nobody answered usefully; the device's own
    /// intents stand. `retryAt` is the relay's own back-off when it gave one.
    case unavailable(retryAt: Date? = nil)
}

struct AIAudioTranscriptionExecution: Sendable {
    var result: AIAudioTranscriptionResult
    var providerName: String
    var fallbackDepth: Int
}

enum AIAudioTranscriptionOutcome: Sendable {
    case unavailable
    case success(AIAudioTranscriptionExecution)
    case failed
    /// 内置 AI 今天的听歌识词次数已经用完。
    case limitReached
    /// 内置 AI 这个月(订阅周期)的听歌识词次数已经用完。
    case monthlyLimitReached
    /// 当前套餐没有听歌识词。
    case notInPlan
    /// 内置 AI 只收 10 分钟以内的歌(资料库里没有时长时才会走到服务端才知道)。
    case tooLong

    case providerFailure(String)

    static func providerFailure(for error: Error) -> Self {
        let detail = AIRecommendationFailureDetail(error)
        if let status = detail.httpStatus {
            return .providerFailure(String(format: String(localized: "ai_error_http_status_format"), status))
        }
        switch detail.kind {
        case .timedOut: return .providerFailure(String(localized: "ai_error_timeout"))
        case .network: return .providerFailure(String(localized: "ai_error_connection"))
        case .notConfigured: return .unavailable
        default: return .failed
        }
    }
}

/// 歌词「智能翻译」现在发不发得出去,发不出去时差哪一步。播放页与设置页据此说明原因、
/// 给出一键解决,而不是悄悄改用系统翻译(电视上是离线翻译包)让人以为智能翻译坏了。
enum LyricsAITranslationReadiness: Hashable, Sendable {
    case ready
    /// 这个地区不提供智能服务。
    case regionUnavailable
    /// 交给内置 AI,但同意页还没点同意(点同意时会一并允许发送内容)。
    case needsBuiltInConsent
    /// 「允许发送内容」没开:自己的服务也不会收到歌词。
    case needsRemoteConsent
    /// 没有能用的服务:没选内置 AI,自己的服务也没有填好模型。
    case noService
}

struct AIRecommendationExecution: Sendable {
    var plan: AIRecommendationPlan
    var providerName: String
    var fallbackDepth: Int
    var resolvedScene: AIRecommendationScene
    var isCached: Bool
}

enum AIRecommendationOutcome: Sendable {
    case unavailable
    case success(AIRecommendationExecution)
    case empty(providerName: String, fallbackDepth: Int)
    case failed(
        AIRecommendationFallbackReason,
        retryAt: Date? = nil,
        detail: AIRecommendationFailureDetail? = nil
    )
}

enum AIRecommendationFallbackReason: Equatable, Sendable {
    case unavailable
    case empty
    case busy
    case minuteLimit
    case dailyLimit
    /// 这个月(订阅周期)的次数用完了,要等下个周期。
    case monthlyLimit
    case regionRestricted
    case deviceRegistration
    case authentication
    case network
    case upstream

    static func classify(_ error: Error) -> AIRecommendationFallbackReason {
        if error is CancellationError {
            return .upstream
        }
        if error is URLError {
            return .network
        }
        if error is AppleIntelligenceQuotaFailure { return .dailyLimit }
        if let error = error as? AppleIntelligenceError {
            switch error {
            case .quotaReached: return .dailyLimit
            case .unavailable, .modelNotReady: return .unavailable
            case .permissionMissing: return .authentication
            case .contextLimit, .refused: return .upstream
            }
        }
        if let relayError = error as? PrimuseAIRelayError {
            if case .requestFailed(let statusCode, let code, _) = relayError {
                switch code {
                case "concurrency_limited", "upstreams_busy":
                    return .busy
                case "minute_request_limit_exhausted", "edge_rate_limited",
                     "installation_rate_limited":
                    return .minuteLimit
                case "daily_request_limit_exhausted", "daily_quota_exhausted",
                     "feature_quota_exhausted":
                    return .dailyLimit
                case "period_quota_exhausted":
                    return .monthlyLimit
                case "country_not_allowed", "region_restricted":
                    return .regionRestricted
                default:
                    break
                }
                if statusCode == 451 {
                    return .regionRestricted
                }
                if statusCode == 429 {
                    return .minuteLimit
                }
            }
            switch PrimuseAIRelayDiagnostic.classify(relayError).category {
            case .regionRestriction:
                return .regionRestricted
            case .deviceRegistration:
                return .deviceRegistration
            case .serviceAuthentication:
                return .authentication
            case .upstream:
                return .upstream
            }
        }
        if let intelligenceError = error as? MusicIntelligenceError {
            switch intelligenceError {
            case .unavailable(.regionRestricted):
                return .regionRestricted
            case .unavailable(.unsupportedDevice), .unavailable(.modelNotReady):
                return .unavailable
            case .unavailable(.missingCredential), .unavailable(.missingConfiguration),
                 .unavailable(.disabled):
                return .authentication
            case .requestFailed(let statusCode) where statusCode == 401 || statusCode == 403:
                return .authentication
            case .requestFailed(let statusCode) where statusCode == 429:
                return .minuteLimit
            case .timedOut:
                return .network
            default:
                return .upstream
            }
        }
        return .upstream
    }

    fileprivate var retriesBriefly: Bool {
        self == .busy
    }
}

/// 推荐请求失败的细节:`AIRecommendationFallbackReason` 把超时和断网都算作 `.network`,
/// 自己服务的 HTTP 拒绝、断网又都落到 `.upstream`。日志要写清楚,AI 歌单也要按它说清
/// 是超时、被拒还是网络不通。只记状态码和错误码,不带地址、密钥或提示词。
struct AIRecommendationFailureDetail: Equatable, Sendable {
    enum Kind: String, Sendable {
        case timedOut
        case network
        /// 服务答了 4xx。
        case rejected
        /// 没发出去:没填密钥、配置不全或停用了。
        case notConfigured
        case cancelled
        case other
    }

    var kind: Kind
    var httpStatus: Int?
    var urlErrorCode: Int?
    /// 内置 AI 回的错误码(`PrimuseAIRelayDiagnostic.code`)。
    var relayCode: String?
    var appleAvailabilityError: AppleIntelligenceError?
    /// 错误的简短名字,只给日志看。
    var summary: String

    init(
        kind: Kind,
        httpStatus: Int? = nil,
        urlErrorCode: Int? = nil,
        relayCode: String? = nil,
        summary: String
    ) {
        self.kind = kind
        self.httpStatus = httpStatus
        self.urlErrorCode = urlErrorCode
        self.relayCode = relayCode
        self.summary = summary
    }

    private static func httpKind(_ code: Int) -> Kind {
        (400..<500).contains(code) ? .rejected : .other
    }

    init(_ error: Error) {
        switch error {
        case is CancellationError:
            self.init(kind: .cancelled, summary: "cancelled")
        case let error as URLError:
            let kind: Kind = switch error.code {
            case .timedOut: .timedOut
            case .cancelled: .cancelled
            default: .network
            }
            self.init(
                kind: kind,
                urlErrorCode: error.code.rawValue,
                relayCode: PrimuseAIRelayDiagnostic.classify(error).code,
                summary: "urlError"
            )
        case let error as PrimuseAIRelayError:
            let code = PrimuseAIRelayDiagnostic.classify(error).code
            if case .requestFailed(let statusCode, _, _) = error {
                self.init(
                    kind: Self.httpKind(statusCode),
                    httpStatus: statusCode,
                    relayCode: code,
                    summary: "relay"
                )
            } else {
                self.init(kind: .other, relayCode: code, summary: "relay")
            }
        case let error as MusicIntelligenceError:
            switch error {
            case .timedOut:
                self.init(kind: .timedOut, summary: "timedOut")
            case .unavailable(let reason):
                let skipped: Set<AIProviderUnavailableReason> = [.missingCredential, .missingConfiguration, .disabled]
                self.init(
                    kind: skipped.contains(reason) ? .notConfigured : .other,
                    summary: "unavailable.\(reason.rawValue)"
                )
                if reason == .unsupportedDevice { appleAvailabilityError = .unavailable }
                if reason == .modelNotReady { appleAvailabilityError = .modelNotReady }
            case .requestFailed(let statusCode):
                self.init(kind: Self.httpKind(statusCode), httpStatus: statusCode, summary: "requestFailed")
            case .invalidConfiguration:
                self.init(kind: .notConfigured, summary: "invalidConfiguration")
            case .invalidResponse:
                self.init(kind: .other, summary: "invalidResponse")
            }
        case let error as OpenAICompatibleProviderError:
            switch error {
            case .missingCredential, .missingGenerationModel, .missingEmbeddingModel:
                self.init(kind: .notConfigured, summary: "\(error)")
            case .invalidConfiguration:
                self.init(kind: .notConfigured, summary: "invalidConfiguration")
            case .transportFailure:
                self.init(kind: .network, summary: "transportFailure")
            case .requestFailed(let statusCode, _):
                self.init(kind: Self.httpKind(statusCode), httpStatus: statusCode, summary: "requestFailed")
            case .responseTooLarge, .invalidResponse:
                self.init(kind: .other, summary: "\(error)")
            }
        case let error as AppleIntelligenceError where error == .unavailable || error == .modelNotReady:
            self.init(kind: .other, summary: "apple.\(error)")
            appleAvailabilityError = error
        default:
            self.init(kind: .other, summary: String(describing: type(of: error)))
        }
    }

    /// AI 歌单生成失败时给的话。编辑器里没有「现有推荐」可保留,所以不用 `statusText`
    /// 那套「已保留现有推荐」的说法;超时、被服务拒绝、网络不通分开说。
    static func playlistMessage(
        reason: AIRecommendationFallbackReason,
        detail: AIRecommendationFailureDetail?
    ) -> String {
        if reason == .unavailable, let error = detail?.appleAvailabilityError { return error.localizedDescription }
        if detail?.kind == .timedOut {
            return String(localized: "ai_playlist_failed_timeout")
        }
        switch reason {
        case .busy:
            return String(localized: "ai_song_discovery_failed_busy")
        case .minuteLimit:
            return String(localized: "ai_song_discovery_failed_minute_limit")
        case .dailyLimit:
            return String(localized: "ai_playlist_failed_daily_limit")
        case .monthlyLimit:
            return String(localized: "ai_playlist_failed_monthly_limit")
        case .regionRestricted:
            return String(localized: "ai_song_discovery_failed_region")
        case .authentication:
            return String(localized: "ai_playlist_failed_authentication")
        case .network:
            return String(localized: "ai_song_discovery_failed_network")
        case .empty:
            return String(localized: "ai_playlist_no_suggestions")
        case .unavailable, .deviceRegistration, .upstream:
            break
        }
        switch detail?.kind {
        case .network:
            return String(localized: "ai_song_discovery_failed_network")
        case .rejected:
            switch detail?.httpStatus {
            case 401?, 403?:
                return String(localized: "ai_playlist_failed_authentication")
            case 429?:
                return String(localized: "ai_song_discovery_failed_minute_limit")
            case let statusCode?:
                return String(
                    format: String(localized: "ai_playlist_failed_rejected_format"),
                    statusCode
                )
            case nil:
                break
            }
        case .notConfigured:
            return String(localized: "ai_playlist_failed_authentication")
        default:
            break
        }
        return String(localized: "ai_song_discovery_failed_generic")
    }
}

/// 一次推荐依次问了几个服务时,给用户看哪个失败原因:以先问、并且真发出去了的那个服务为准。
/// 没填密钥这类根本没发出去的后备服务只在谁都没发出去时才算。以前最后一个后备服务的原因
/// 盖掉前面的,内置 AI 出了错却显示成后备服务的「鉴权失败」或「网络连接不可用」。
/// 稍后再试的时间仍跟最后一次失败走,和原来一样。
struct AIRecommendationFailureTally {
    private var reported: (reason: AIRecommendationFallbackReason, detail: AIRecommendationFailureDetail)?
    private var skipped: (reason: AIRecommendationFallbackReason, detail: AIRecommendationFailureDetail)?
    private(set) var retryAt: Date?

    mutating func note(_ error: Error) {
        let failure = (
            reason: AIRecommendationFallbackReason.classify(error),
            detail: AIRecommendationFailureDetail(error)
        )
        retryAt = (error as? PrimuseAIRelayError)?.retryAt
        if failure.detail.kind == .notConfigured {
            if skipped == nil { skipped = failure }
        } else if reported == nil {
            reported = failure
        }
    }

    var shown: (reason: AIRecommendationFallbackReason, detail: AIRecommendationFailureDetail?) {
        guard let failure = reported ?? skipped else { return (.upstream, nil) }
        return (failure.reason, failure.detail)
    }
}

actor PrimuseRelayRecommendationCoordinator {
    private struct QueueTail {
        var identifier: UInt64
        var task: Task<Void, Never>
    }

    private let client: PrimuseAIRelayClient
    private let transientRetryDelay: Duration
    private var inFlight: [AIRecommendationRequest: Task<AIRecommendationPlan, Error>] = [:]
    private var queueTail: QueueTail?
    private var nextIdentifier: UInt64 = 0

    init(
        client: PrimuseAIRelayClient,
        transientRetryDelay: Duration = .seconds(1)
    ) {
        self.client = client
        self.transientRetryDelay = transientRetryDelay
    }

    func recommendations(_ request: AIRecommendationRequest) async throws
        -> AIRecommendationPlan {
        if let existing = inFlight[request] {
            return try await existing.value
        }

        nextIdentifier &+= 1
        let identifier = nextIdentifier
        let predecessor = queueTail?.task
        let client = client
        let retryDelay = transientRetryDelay
        let operation = Task<AIRecommendationPlan, Error> {
            if let predecessor {
                await predecessor.value
            }
            do {
                return try await client.recommendations(request)
            } catch {
                guard AIRecommendationFallbackReason.classify(error).retriesBriefly else {
                    throw error
                }
                if let retryAt = (error as? PrimuseAIRelayError)?.retryAt {
                    guard retryAt.timeIntervalSinceNow <= 2 else { throw error }
                    try await Task.sleep(for: .seconds(max(0, retryAt.timeIntervalSinceNow)))
                } else {
                    try await Task.sleep(for: retryDelay)
                }
                return try await client.recommendations(request)
            }
        }
        inFlight[request] = operation
        let completion = Task<Void, Never> {
            _ = try? await operation.value
        }
        queueTail = QueueTail(identifier: identifier, task: completion)

        do {
            let plan = try await operation.value
            finish(request: request, identifier: identifier)
            return plan
        } catch {
            finish(request: request, identifier: identifier)
            throw error
        }
    }

    private func finish(request: AIRecommendationRequest, identifier: UInt64) {
        inFlight[request] = nil
        if queueTail?.identifier == identifier {
            queueTail = nil
        }
    }
}

struct PrimuseAIRelayConnectionReport: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case available(PrimuseAIRelayAuthenticationMethod)
        case unavailable(PrimuseAIRelayDiagnostic)
    }

    enum Fallback: Equatable, Sendable {
        case none
        case remoteProvider(String)
        case localOnly
    }

    var outcome: Outcome
    var fallback: Fallback

    var isDirectlyAvailable: Bool {
        if case .available = outcome { return true }
        return false
    }

    var isDegraded: Bool {
        switch (outcome, fallback) {
        case (.available(.storeKitFallback), _),
             (.unavailable(_), .remoteProvider(_)):
            return true
        default:
            return false
        }
    }
}

@MainActor
@Observable
final class MusicIntelligenceService {
    let settingsStore: AISettingsStore
    let lyricsTranscriptionSettingsStore: LyricsTranscriptionSettingsStore
    let regionAvailability: AIRegionAvailabilityService
    private(set) var lyricsTranscriptionCredentialAvailable = false
    private(set) var builtInLyricAlignmentOffered = false

    /// 内置 AI 的后台有没有配好转写模型(service-info 说的),且当前套餐能用;没问到
    /// 之前当作没有,免得给出一个点了必失败的入口。
    private(set) var builtInTranscriptionOffered = false
    /// 后台开放了听歌识词,但当前套餐没有(免费档不给,或转写线路只留给更高的套餐)。
    private(set) var builtInTranscriptionNotInPlan = false
    @ObservationIgnored private var builtInTranscriptionCheckedAt: Date?
    /// 内置 AI 有没有给文稿生成配转写模型、当前套餐能不能用(#314);没问到之前当作没有。
    private(set) var builtInTranscriptGenerationOffered = false
    private(set) var builtInTranscriptGenerationNotInPlan = false
    @ObservationIgnored private var builtInTranscriptGenerationCheckedAt: Date?
    /// 内置 AI 回过「没有罗马音这项功能」（中转还是老版本）的时间。几个小时之内不再问它，
    /// 罗马音直接用本机生成，设置页据此说明。
    private(set) var builtInRomanizationUnsupportedAt: Date?
    /// 内置 AI 的额度,设置页的「额度」区块读它;每次调用的回复都会顺带更新。
    let builtInQuota: BuiltInAIQuotaModel
    /// 中转收不收 AI 额度兑换码(service-info 说的);没问到之前当作不收,不给一个点了必失败的入口。
    private(set) var builtInRedeemOffered = false
    @ObservationIgnored private var builtInRedeemCheckedAt: Date?

    private let credentialStore: any AICredentialStoring
    private let engine: MusicIntelligenceEngine
    /// 诊断报告上传也走它:同一台设备只该有一份注册凭据,两个客户端各自注册会互相覆盖。
    let primuseRelayClient: PrimuseAIRelayClient
    private let primuseRelayRecommendationCoordinator: PrimuseRelayRecommendationCoordinator
    @ObservationIgnored private var semanticPlanCache: [SemanticPlanCacheKey: SemanticPlanCacheEntry] = [:]
    @ObservationIgnored private var recommendationCache: [
        RecommendationCacheKey: RecommendationCacheEntry
    ] = [:]
    @ObservationIgnored private var primuseRelaySemanticPlanCache: [
        PrimuseRelaySemanticCacheKey: SemanticPlanCacheEntry
    ] = [:]
    @ObservationIgnored private var primuseRelayRecommendationCache: [
        PrimuseRelayRecommendationCacheKey: RecommendationCacheEntry
    ] = [:]
    private let recommendationReuseStore: AIRecommendationReuseStore

    init(
        settingsStore: AISettingsStore = AISettingsStore(),
        lyricsTranscriptionSettingsStore: LyricsTranscriptionSettingsStore? = nil,
        regionAvailability: AIRegionAvailabilityService = AIRegionAvailabilityService(),
        credentialStore: any AICredentialStoring = AICredentialStore(),
        recommendationReuseDefaults: UserDefaults = .standard
    ) {
        self.settingsStore = settingsStore
        recommendationReuseStore = AIRecommendationReuseStore(defaults: recommendationReuseDefaults)
        self.lyricsTranscriptionSettingsStore = lyricsTranscriptionSettingsStore
            ?? LyricsTranscriptionSettingsStore(legacySettingsStore: settingsStore)
        self.regionAvailability = regionAvailability
        self.credentialStore = credentialStore
        engine = MusicIntelligenceEngine(credentialStore: credentialStore, appleCloudAuthorization: { id in
            await MainActor.run {
                settingsStore.hasExplicitRemoteConsent && settingsStore.providerSet.providers.contains {
                    $0.id == id && $0.isEnabled && $0.backend == .appleOnDevice && $0.allowsPrivateCloudComputeFallback
                }
            }
        })
        let builtInQuota = BuiltInAIQuotaModel()
        self.builtInQuota = builtInQuota
        let primuseRelayClient = PrimuseAIRelayClient(onQuota: { quota in
            Task { @MainActor in builtInQuota.record(quota) }
        })
        self.primuseRelayClient = primuseRelayClient
        primuseRelayRecommendationCoordinator = PrimuseRelayRecommendationCoordinator(
            client: primuseRelayClient
        )
        let refreshTranscriptionSettings: () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.prepareLyricsTranscriptionCredentialMigration()
            }
        }
        self.settingsStore.externalReloadHandler = refreshTranscriptionSettings
        self.lyricsTranscriptionSettingsStore.externalReloadHandler = refreshTranscriptionSettings
    }
}

extension MusicIntelligenceService {
    private static let semanticPlanCacheLifetime: TimeInterval = 15 * 60
    private static let semanticPlanCacheLimit = 64
    private static let recommendationCacheLifetime: TimeInterval = 6 * 60 * 60
    private static let recommendationCacheLimit = 24

    private static let builtInRomanizationRetryInterval: TimeInterval = 6 * 3600

    private static let builtInRecommendationLogRoute = "built-in"

    private static let builtInRecommendationRoute = "builtIn"
}

extension MusicIntelligenceService {
    func refreshLyricAlignmentOffer() async {
        guard settingsStore.primuseAIEnabled, settingsStore.hasBuiltInAIConsent,
              PrimuseAIRelayClient.isSupportedOnCurrentDevice,
              AIAvailabilityPolicy.decision(for: .bundledRemote, regionContext: regionAvailability.context).isAllowed else {
            builtInLyricAlignmentOffered = false
            return
        }
        builtInLyricAlignmentOffered = await primuseRelayClient.isLyricAlignmentOffered() ?? false
    }

    func canAlignLyrics(of song: Song) -> Bool {
        builtInLyricAlignmentOffered && settingsStore.primuseAIEnabled && settingsStore.hasBuiltInAIConsent
            && PrimuseAIRelayClient.isSupportedOnCurrentDevice
            && AIAvailabilityPolicy.decision(for: .bundledRemote, regionContext: regionAvailability.context).isAllowed
            && song.sourceID != AppleMusicLibraryIdentity.sourceID && song.cueSheetPath == nil
            && song.duration > 0 && song.duration <= 600
    }

    func alignLyrics(at audioFileURL: URL, song: Song, document: LyricsEditorDocument,
                     language: String, hasExplicitUploadConsent: Bool) async throws -> LyricAlignmentExecution {
        #if os(tvOS)
        throw LyricAlignmentFailure.unavailable
        #else
        let regionSnapshot = regionAvailability.snapshot
        guard hasExplicitUploadConsent, canAlignLyrics(of: song), LyricAlignment.languages.contains(language) else {
            throw LyricAlignmentFailure.unavailable
        }
        _ = try LyricAlignment.requestLines(document: document, duration: song.duration)
        let compact = try await OfflineAudioCompactor.encodeForTranscription(original: audioFileURL, expectedDuration: song.duration)
        defer { try? FileManager.default.removeItem(at: compact.url) }
        let duration = try await AVURLAsset(url: compact.url).load(.duration).seconds
        let lines = try LyricAlignment.requestLines(document: document, duration: duration)
        try Task.checkCancellation()
        guard regionSnapshot == regionAvailability.snapshot, canAlignLyrics(of: song) else { throw LyricAlignmentFailure.unavailable }
        let output = try await primuseRelayClient.alignLyrics(fileURL: compact.url, lines: lines, language: language)
        try Task.checkCancellation()
        guard regionSnapshot == regionAvailability.snapshot, canAlignLyrics(of: song) else { throw LyricAlignmentFailure.unavailable }
        return LyricAlignmentExecution(
            document: try LyricAlignment.applying(output, to: document, duration: duration),
            alignedLineCount: output.lines.filter { $0.status == "aligned" }.count
        )
        #endif
    }

    private struct SemanticPlanCacheKey: Hashable {
        var profileID: UUID
        var baseURL: String
        var model: String
        var apiStyle: AICompatibleAPIStyle
        var apiPathMode: AIAPIPathMode
        var authenticationStyle: AIAuthenticationStyle
        var query: String
        var languageCode: String
        var regionRevision: UInt64
    }

    private struct SemanticPlanCacheEntry {
        var plan: AISemanticSearchPlan
        var createdAt: TimeInterval
    }

    private struct PrimuseRelaySemanticCacheKey: Hashable {
        var query: String
        var languageCode: String
        var regionRevision: UInt64
    }

    private struct RecommendationCacheKey: Hashable {
        var profileID: UUID
        var baseURL: String
        var model: String
        var apiStyle: AICompatibleAPIStyle
        var apiPathMode: AIAPIPathMode
        var authenticationStyle: AIAuthenticationStyle
        var request: AIRecommendationRequest
        var regionRevision: UInt64
    }

    private struct RecommendationCacheEntry {
        var plan: AIRecommendationPlan
        var createdAt: TimeInterval
    }

    private struct PrimuseRelayRecommendationCacheKey: Hashable {
        var request: AIRecommendationRequest
        var regionRevision: UInt64
    }

    func start() {
        settingsStore.observeAppleAvailability()
        regionAvailability.start { [weak self] in
            self?.semanticPlanCache.removeAll(keepingCapacity: true)
            self?.recommendationCache.removeAll(keepingCapacity: true)
            self?.primuseRelaySemanticPlanCache.removeAll(keepingCapacity: true)
            self?.primuseRelayRecommendationCache.removeAll(keepingCapacity: true)
        }
        Task { @MainActor [weak self] in
            await self?.settingsStore.refreshAppleAvailability()
            await self?.prepareLyricsTranscriptionCredentialMigration()
            await self?.refreshBuiltInTranscriptionOffer()
            await self?.sendPrimuseRelayStoreProofIfNeeded()
        }
    }

    /// 更新后把这一版的 App Store 签名交易发给内置 AI 一次,后台据此看到构建号和
    /// App Store/TestFlight;内置 AI 关着或还没同意时不发。
    private func sendPrimuseRelayStoreProofIfNeeded() async {
        guard settingsStore.prefersPrimuseAI, settingsStore.hasBuiltInAIConsent,
              PrimuseAIRelayClient.isSupportedOnCurrentDevice else { return }
        await primuseRelayClient.sendStoreProofIfNeeded()
    }

    /// 问一次内置 AI 有没有开放听歌识词;半小时内问过就不再问(`force` 除外)。
    /// 内置 AI 关着或还没同意时不问。套餐要签名请求才查得到(第一次会注册这台设备),
    /// 只在打开了听歌识词并选了内置 AI 识别、或打开设置页(`force`)时查;
    /// 查不到套餐就只看后台开没开。
    func refreshBuiltInTranscriptionOffer(force: Bool = false) async {
        guard settingsStore.primuseAIEnabled, settingsStore.hasBuiltInAIConsent,
              PrimuseAIRelayClient.isSupportedOnCurrentDevice else { return }
        if !force, let checkedAt = builtInTranscriptionCheckedAt,
           Date().timeIntervalSince(checkedAt) < 30 * 60 {
            return
        }
        guard let offered = await primuseRelayClient.isAudioTranscriptionOffered() else { return }
        var inPlan = true
        if offered,
           force || (lyricsTranscriptionSettingsStore.usesBuiltIn
                     && lyricsTranscriptionSettingsStore.isEnabled),
           let planned = await primuseRelayClient.isAudioTranscriptionInPlan() {
            inPlan = planned
        }
        builtInTranscriptionCheckedAt = Date()
        builtInTranscriptionOffered = offered && inPlan
        builtInTranscriptionNotInPlan = offered && !inPlan
    }

    var builtInQuotaAccess: BuiltInAIQuotaAccess {
        BuiltInAIQuotaAccess(
            isEnabled: settingsStore.primuseAIEnabled,
            hasConsent: settingsStore.hasBuiltInAIConsent,
            isSupported: PrimuseAIRelayClient.isSupportedOnCurrentDevice
        )
    }

    /// 额度区块始终可见;查询仍须先启用服务并取得同意。
    var canRefreshBuiltInQuota: Bool {
        builtInQuotaAccess.canRefresh
    }

    var builtInQuotaSummary: String {
        if let status = BuiltInAIQuotaText.status(builtInQuotaAccess) { return status }
        if let today = builtInQuota.overview?.today {
            return BuiltInAIQuotaText.remaining(today)
        }
        return String(localized: builtInQuota.isLoading ? "ai_quota_loading" : "ai_quota_unavailable")
    }

    /// 打开设置页时读一次额度;刚读过、还没到每日重置就不再问(`force` 除外)。
    func refreshBuiltInQuota(force: Bool = false) async {
        guard canRefreshBuiltInQuota else { return }
        let client = primuseRelayClient
        await builtInQuota.refresh(force: force) { await client.quotaOverview() }
    }

    /// 问一次中转收不收兑换码;半小时内问过就不再问(`force` 除外)。和额度查询同一个前提:
    /// 开着内置 AI、同意过、这台设备能用。读不到时保留上次的结果。
    func refreshBuiltInRedeemOffer(force: Bool = false) async {
        guard canRefreshBuiltInQuota else {
            builtInRedeemOffered = false
            return
        }
        if !force, let checkedAt = builtInRedeemCheckedAt,
           Date().timeIntervalSince(checkedAt) < 30 * 60 {
            return
        }
        guard let offered = await primuseRelayClient.redeemCodesAvailability() else { return }
        builtInRedeemCheckedAt = Date()
        builtInRedeemOffered = offered
    }

    /// 兑换 AI 额度兑换码。码先在本机规范一遍,格式不对直接报,不占中转的输错次数;
    /// 成功后重读额度和听歌识词、文稿生成的开放情况(新套餐可能多给了功能)。
    func redeemBuiltInAICode(_ raw: String) async throws -> AIRedeemCode.Redemption {
        guard let body = AIRedeemCode.normalized(raw) else { throw AIRedeemCode.Failure.malformed }
        guard canRefreshBuiltInQuota else { throw AIRedeemCode.Failure.unavailable }
        let redemption = try await primuseRelayClient.redeemCode(body: body)
        await refreshBuiltInQuota(force: true)
        await refreshBuiltInTranscriptionOffer(force: true)
        return redemption
    }

    /// 内置 AI 这条路现在能不能用(不看用户选没选它)。
    var isBuiltInTranscriptionReady: Bool {
        settingsStore.primuseAIEnabled
            && settingsStore.hasBuiltInAIConsent
            && PrimuseAIRelayClient.isSupportedOnCurrentDevice
            && AIAvailabilityPolicy.decision(
                for: .bundledRemote,
                regionContext: regionAvailability.context
            ).isAllowed
            && builtInTranscriptionOffered
    }

    func canTranscribeAudio(of song: Song) -> Bool {
        #if os(iOS) || os(macOS)
        if OnDeviceSpeechTranscription.isAvailable, SongTranscriptionMethod.onDevice.supports(song) { return true }
        #endif
        return canUseCloudTranscription(for: song, usesBuiltIn: true) || canUseCloudTranscription(for: song, usesBuiltIn: false)
    }

    func canUseCloudTranscription(for song: Song, usesBuiltIn: Bool) -> Bool {
        let method: SongTranscriptionMethod = usesBuiltIn ? .builtIn : .ownKey
        return method.supports(song) && isCloudTranscriptionConfigured(usesBuiltIn: usesBuiltIn)
    }

    var shouldExposeRemoteConfiguration: Bool {
        regionAvailability.remoteProviderDecision.shouldExposeConfiguration
    }

    var shouldShowRemoteRecommendations: Bool {
        settingsStore.recommendationsEnabled && shouldExposeRemoteConfiguration
    }

    /// 这个功能要不要先问内置 AI:按智能设置里的分工,跟随默认的看内置 AI 开没开。
    private func asksBuiltInFirst(_ feature: AIFeature) -> Bool {
        settingsStore.primuseAIEnabled && settingsStore.providerSet.asksBuiltInFirst(
            for: feature,
            relayEnabled: settingsStore.prefersPrimuseAI
        )
    }

    /// 这个功能选的是内置 AI,而且这台设备、这个地区用得了(不看同意过没有)。
    private func isPrimuseRelaySelected(for feature: AIFeature) -> Bool {
        let decision = AIAvailabilityPolicy.decision(for: .bundledRemote, regionContext: regionAvailability.context)
        return asksBuiltInFirst(feature)
            && PrimuseAIRelayClient.isSupportedOnCurrentDevice
            && decision.isAllowed
    }

    /// 这个功能的提示词最多多长:交给内置 AI 时 160 字(服务端按这个收),只用自己的服务时放开。
    func promptCharacterLimit(for feature: AIFeature) -> Int {
        AIRecommendationIntentStoragePolicy.maximumPromptLength(usesBuiltInAI: isPrimuseRelaySelected(for: feature))
    }

    /// 这个功能现在可以交给内置 AI:选了它,并且在同意页点过同意。没同意时
    /// 自动功能当作内置 AI 没开,按需功能由界面先弹同意页(`needsBuiltInConsent`)。
    private func isPrimuseRelayAvailable(for feature: AIFeature) -> Bool {
        settingsStore.hasBuiltInAIConsent && isPrimuseRelaySelected(for: feature)
    }

    /// 这个功能要交给内置 AI,但同意页还没点过同意:按需功能点了之后先弹同意页。
    func needsBuiltInConsent(for feature: AIFeature) -> Bool {
        !settingsStore.hasBuiltInAIConsent && isPrimuseRelaySelected(for: feature)
    }

    var lyricsAITranslationReadiness: LyricsAITranslationReadiness {
        guard shouldExposeRemoteConfiguration else { return .regionUnavailable }
        let ownProviders = canUseOwnProviders(for: .lyricsTranslation, regionContext: regionAvailability.context)
        if needsBuiltInConsent(for: .lyricsTranslation), !ownProviders {
            return .needsBuiltInConsent
        }
        if isPrimuseRelayAvailable(for: .lyricsTranslation) { return .ready }
        guard settingsStore.hasExplicitRemoteConsent || hasOnDeviceProvider(for: .lyricsTranslation) else { return .needsRemoteConsent }
        if ownProviders { return .ready }
        return .noService
    }

    var lyricsAIRomanizationReadiness: LyricsAITranslationReadiness {
        guard shouldExposeRemoteConfiguration else { return .regionUnavailable }
        let ownProviders = canUseOwnProviders(for: .lyricsRomanization, regionContext: regionAvailability.context)
        if needsBuiltInConsent(for: .lyricsRomanization), !ownProviders {
            return .needsBuiltInConsent
        }
        if isPrimuseRelayAvailable(for: .lyricsRomanization) { return .ready }
        guard settingsStore.hasExplicitRemoteConsent || hasOnDeviceProvider(for: .lyricsRomanization) else { return .needsRemoteConsent }
        if ownProviders { return .ready }
        return .noService
    }

    var isBuiltInRomanizationUnsupported: Bool {
        guard let builtInRomanizationUnsupportedAt else { return false }
        return Date().timeIntervalSince(builtInRomanizationUnsupportedAt) < Self.builtInRomanizationRetryInterval
    }

    /// 罗马音交给内置 AI，但中转暂不支持、也没有自己的服务接手：设置页说明已改用本机生成。
    var lyricsRomanizationFellBackFromBuiltIn: Bool {
        isBuiltInRomanizationUnsupported
            && isPrimuseRelayAvailable(for: .lyricsRomanization)
            && !canUseOwnProviders(for: .lyricsRomanization, regionContext: regionAvailability.context)
    }

    /// 生成结果缓存用的引擎身份：内置 AI，或者分工里排第一的那个服务和模型。
    var lyricsRomanizationEngineID: String? {
        if isPrimuseRelayAvailable(for: .lyricsRomanization), !isBuiltInRomanizationUnsupported {
            return "ai.builtin"
        }
        guard let configuration = routedProviders(for: .lyricsRomanization)
            .first(where: { !$0.generationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return nil
        }
        return "ai.\(configuration.id.uuidString).\(configuration.generationModel)"
    }

    /// 内置 AI 选上了并且同意过,真的会被用到。
    var isBuiltInAIActive: Bool {
        settingsStore.prefersPrimuseAI && settingsStore.hasBuiltInAIConsent
    }

    /// Primuse AI 的同意不同时授权第三方服务或 Apple 私有云。
    func acceptBuiltInAIConsent() throws {
        settingsStore.recordBuiltInAIConsent()
    }

    /// 撤回同意:内置 AI 的选择留着,之后不再发任何请求,直到再次同意。
    func withdrawBuiltInAIConsent() {
        settingsStore.withdrawBuiltInAIConsent()
        primuseRelaySemanticPlanCache.removeAll(keepingCapacity: true)
        primuseRelayRecommendationCache.removeAll(keepingCapacity: true)
        builtInTranscriptionOffered = false
        builtInTranscriptionNotInPlan = false
        builtInTranscriptionCheckedAt = nil
        builtInRedeemOffered = false
        builtInRedeemCheckedAt = nil
    }

    private var primuseRelayProviderName: String {
        String(localized: "ai_primuse_relay_name")
    }

    private func hasPrimuseConsent(for feature: AIFeature) -> Bool {
        guard settingsStore.hasBuiltInAIConsent else { return false }
        switch feature {
        case .recommendations, .listeningMood: return settingsStore.servicePreferences.primuseListeningConsent
        default: return true
        }
    }

    private func canUsePrimuseRelay(
        feature: AIFeature,
        captured: AIRegionSnapshot,
        latest: AIRegionSnapshot
    ) -> Bool {
        guard captured == latest,
              hasPrimuseConsent(for: feature),
              asksBuiltInFirst(feature),
              PrimuseAIRelayClient.isSupportedOnCurrentDevice else { return false }
        return AIAvailabilityPolicy.decision(for: .bundledRemote, regionContext: latest.context).isAllowed
    }

    private func primuseRelayFallbackReason(
        feature: AIFeature,
        captured: AIRegionSnapshot,
        latest: AIRegionSnapshot
    ) -> AIRecommendationFallbackReason {
        guard hasPrimuseConsent(for: feature), asksBuiltInFirst(feature) else {
            return .unavailable
        }
        guard PrimuseAIRelayClient.isSupportedOnCurrentDevice else {
            return .deviceRegistration
        }
        guard captured == latest,
              AIAvailabilityPolicy.decision(
                for: .bundledRemote,
                regionContext: latest.context
              ).isAllowed else {
            return .regionRestricted
        }
        return .unavailable
    }

    var isSemanticSearchConfigured: Bool {
        let decision = regionAvailability.remoteProviderDecision
        guard settingsStore.semanticSearchEnabled else { return false }
        if hasOnDeviceProvider(for: .semanticSearch) { return true }
        let hasCustomProvider = routedProviders(for: .semanticSearch).contains {
                !$0.generationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && AIProviderRegionPolicy.allows(
                        configuration: $0,
                        region: regionAvailability.context.region,
                        purpose: .generation
                    )
            }
            && decision.isAllowed
            && (!decision.requiresExplicitConsent || settingsStore.hasExplicitRemoteConsent)
        return isPrimuseRelayAvailable(for: .semanticSearch) || hasCustomProvider
    }

    private func listeningAllowed(for feature: AIFeature) -> Bool {
        if asksBuiltInFirst(feature) { return settingsStore.servicePreferences.primuseListeningConsent }
        return settingsStore.hasExplicitListeningContextConsent || hasOnDeviceProvider(for: feature)
    }

    var canUseRecommendationContext: Bool { listeningAllowed(for: .recommendations) }

    var isPersonalizedRecommendationsConfigured: Bool {
        guard settingsStore.recommendationsEnabled, canUseRecommendationContext else { return false }
        if isPrimuseRelayAvailable(for: .recommendations) || hasOnDeviceProvider(for: .recommendations) { return true }
        return settingsStore.hasExplicitListeningContextConsent && regionAvailability.remoteProviderDecision.isAllowed
            && routedProviders(for: .recommendations).contains {
                !$0.generationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && AIProviderRegionPolicy.allows(configuration: $0, region: regionAvailability.context.region, purpose: .generation)
            }
    }

    var isAudioTranscriptionConfigured: Bool {
        isCloudTranscriptionConfigured(usesBuiltIn: lyricsTranscriptionSettingsStore.usesBuiltIn)
    }

    private func isCloudTranscriptionConfigured(usesBuiltIn: Bool) -> Bool {
        if usesBuiltIn {
            return lyricsTranscriptionSettingsStore.isEnabled
                && lyricsTranscriptionSettingsStore.hasExplicitAudioUploadConsent
                && isBuiltInTranscriptionReady
        }
        let decision = regionAvailability.remoteProviderDecision
        let configuration = lyricsTranscriptionSettingsStore.configuration
        return lyricsTranscriptionSettingsStore.isEnabled
            && AIAudioTranscriptionPolicy.supports(configuration: configuration)
            && lyricsTranscriptionCredentialAvailable
            && AIProviderRegionPolicy.allows(
                configuration: configuration,
                region: regionAvailability.context.region,
                purpose: .generation
            )
            && lyricsTranscriptionSettingsStore.hasExplicitAudioUploadConsent
            && decision.isAllowed
            && (!decision.requiresExplicitConsent
                || lyricsTranscriptionSettingsStore.hasExplicitAudioUploadConsent)
    }

    func semanticSearchPlan(for query: String) async -> AISemanticSearchPlan? {
        guard case .success(let execution) = await semanticSearchOutcome(for: query) else {
            return nil
        }
        return execution.plan
    }

    func semanticSearchOutcome(
        for query: String,
        onStreamEvent: ((AISemanticSearchStreamEvent) async -> Void)? = nil
    ) async -> AISemanticSearchOutcome {
        let consent = settingsStore.hasExplicitRemoteConsent
        let regionSnapshot = regionAvailability.snapshot
        let region = regionSnapshot.context
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSemanticSearchConfigured, !trimmedQuery.isEmpty else { return .unavailable }

        let languageCode = Locale.current.language.languageCode?.identifier ?? ""
        let now = ProcessInfo.processInfo.systemUptime
        let normalizedQuery = trimmedQuery.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: .current
        )
        var lastEmptyProvider: (name: String, fallbackDepth: Int)?
        var customFallbackOffset = 0

        if isPrimuseRelayAvailable(for: .semanticSearch) {
            guard canUsePrimuseRelay(
                feature: .semanticSearch,
                captured: regionSnapshot,
                latest: regionAvailability.snapshot
            ) else { return .failed }
            customFallbackOffset = 1
            let cacheKey = PrimuseRelaySemanticCacheKey(
                query: normalizedQuery,
                languageCode: languageCode,
                regionRevision: regionSnapshot.revision
            )
            if let cached = primuseRelaySemanticPlanCache[cacheKey],
               now - cached.createdAt <= Self.semanticPlanCacheLifetime {
                return .success(AISemanticSearchExecution(
                    plan: cached.plan,
                    providerID: PrimuseAIRelayClient.providerID,
                    providerName: primuseRelayProviderName,
                    fallbackDepth: 0
                ))
            }

            do {
                let request = AISemanticSearchRequest(
                    query: trimmedQuery,
                    languageCode: languageCode.isEmpty ? nil : languageCode
                )
                let plan: AISemanticSearchPlan
                if let onStreamEvent {
                    var completedPlan: AISemanticSearchPlan?
                    for try await event in await primuseRelayClient.semanticSearchEvents(request) {
                        try Task.checkCancellation()
                        guard canUsePrimuseRelay(
                            feature: .semanticSearch,
                            captured: regionSnapshot,
                            latest: regionAvailability.snapshot
                        ) else { return .failed }
                        switch event {
                        case .reset, .term:
                            await onStreamEvent(event)
                        case .completed(let value):
                            completedPlan = value
                        }
                    }
                    guard let completedPlan else {
                        throw PrimuseAIRelayError.invalidResponse
                    }
                    plan = completedPlan
                } else {
                    plan = try await primuseRelayClient.interpretSearch(request)
                }
                guard canUsePrimuseRelay(
                    feature: .semanticSearch,
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot
                ) else { return .failed }
                guard !plan.expandedTerms.isEmpty || !plan.themes.isEmpty || !plan.moods.isEmpty else {
                    lastEmptyProvider = (primuseRelayProviderName, 0)
                    throw PrimuseAIRelayError.invalidResponse
                }
                primuseRelaySemanticPlanCache[cacheKey] = SemanticPlanCacheEntry(
                    plan: plan,
                    createdAt: now
                )
                if primuseRelaySemanticPlanCache.count > Self.semanticPlanCacheLimit,
                   let oldestKey = primuseRelaySemanticPlanCache.min(by: {
                       $0.value.createdAt < $1.value.createdAt
                   })?.key {
                    primuseRelaySemanticPlanCache[oldestKey] = nil
                }
                return .success(AISemanticSearchExecution(
                    plan: plan,
                    providerID: PrimuseAIRelayClient.providerID,
                    providerName: primuseRelayProviderName,
                    fallbackDepth: 0
                ))
            } catch is CancellationError {
                return .failed
            } catch {
                // A user-configured provider remains available as a fallback.
            }
        }

        let providers = routedProviders(for: .semanticSearch).filter {
            !$0.generationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && AIProviderRegionPolicy.allows(
                    configuration: $0,
                    region: region.region,
                    purpose: .generation
                )
        }
        for (fallbackDepth, configuration) in providers.enumerated() {
            let effectiveFallbackDepth = fallbackDepth + customFallbackOffset
            guard AIRegionRequestPolicy.canSendRemoteRequest(
                captured: regionSnapshot,
                latest: regionAvailability.snapshot,
                configuration: configuration
            ) else { return .failed }
            let cacheKey = SemanticPlanCacheKey(
                profileID: configuration.id,
                baseURL: configuration.baseURL,
                model: configuration.generationModel,
                apiStyle: configuration.apiStyle,
                apiPathMode: configuration.apiPathMode,
                authenticationStyle: configuration.authenticationStyle,
                query: normalizedQuery,
                languageCode: languageCode,
                regionRevision: regionSnapshot.revision
            )
            if let cached = semanticPlanCache[cacheKey],
               now - cached.createdAt <= Self.semanticPlanCacheLifetime {
                return .success(AISemanticSearchExecution(
                    plan: cached.plan,
                    providerID: configuration.id,
                    providerName: configuration.displayName,
                    fallbackDepth: effectiveFallbackDepth
                ))
            }

            do {
                let plan = try await engine.interpretSearch(
                    AISemanticSearchRequest(
                        query: trimmedQuery,
                        languageCode: languageCode.isEmpty ? nil : languageCode
                    ),
                    configuration: configuration,
                    regionContext: region,
                    hasExplicitRemoteConsent: consent,
                    requestAuthorization: regionAuthorization(
                        for: regionSnapshot,
                        configuration: configuration
                    )
                )
                guard AIRegionRequestPolicy.canCommitRemoteResponse(
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot,
                    configuration: configuration
                ) else { return .failed }
                guard !plan.expandedTerms.isEmpty || !plan.themes.isEmpty || !plan.moods.isEmpty else {
                    lastEmptyProvider = (configuration.displayName, effectiveFallbackDepth)
                    continue
                }
                semanticPlanCache[cacheKey] = SemanticPlanCacheEntry(plan: plan, createdAt: now)
                if semanticPlanCache.count > Self.semanticPlanCacheLimit,
                   let oldestKey = semanticPlanCache.min(by: {
                       $0.value.createdAt < $1.value.createdAt
                   })?.key {
                    semanticPlanCache[oldestKey] = nil
                }
                return .success(AISemanticSearchExecution(
                    plan: plan,
                    providerID: configuration.id,
                    providerName: configuration.displayName,
                    fallbackDepth: effectiveFallbackDepth
                ))
            } catch is CancellationError {
                return .failed
            } catch {
                continue
            }
        }
        if let lastEmptyProvider {
            return .empty(
                providerName: lastEmptyProvider.name,
                fallbackDepth: lastEmptyProvider.fallbackDepth
            )
        }
        return .failed
    }

    func translateLyrics(
        _ candidates: [LyricTranslationCandidate],
        targetLanguageCode: String,
        onStreamEvent: ((AILyricsTranslationStreamEvent) -> Void)? = nil
    ) async -> AILyricsTranslationExecution? {
        let regionSnapshot = regionAvailability.snapshot
        let consent = settingsStore.hasExplicitRemoteConsent
        guard consent || hasOnDeviceProvider(for: .lyricsTranslation) || isPrimuseRelayAvailable(for: .lyricsTranslation), !candidates.isEmpty else { return nil }

        var customFallbackOffset = 0
        if isPrimuseRelayAvailable(for: .lyricsTranslation) {
            guard canUsePrimuseRelay(
                feature: .lyricsTranslation,
                captured: regionSnapshot,
                latest: regionAvailability.snapshot
            ) else { return nil }
            customFallbackOffset = 1
            do {
                let translations: [String: String]
                if let onStreamEvent {
                    var completedTranslations: [String: String]?
                    for try await event in await primuseRelayClient.lyricsTranslationEvents(
                        candidates,
                        targetLanguageCode: targetLanguageCode
                    ) {
                        try Task.checkCancellation()
                        guard canUsePrimuseRelay(
                            feature: .lyricsTranslation,
                            captured: regionSnapshot,
                            latest: regionAvailability.snapshot
                        ) else { return nil }
                        switch event {
                        case .reset, .translation:
                            onStreamEvent(event)
                        case .completed(let value):
                            completedTranslations = value
                        }
                    }
                    guard let completedTranslations else {
                        throw PrimuseAIRelayError.invalidResponse
                    }
                    translations = completedTranslations
                } else {
                    translations = try await primuseRelayClient.translateLyrics(
                        candidates,
                        targetLanguageCode: targetLanguageCode
                    )
                }
                guard canUsePrimuseRelay(
                    feature: .lyricsTranslation,
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot
                ), !translations.isEmpty else { return nil }
                return AILyricsTranslationExecution(
                    translations: translations,
                    providerName: primuseRelayProviderName,
                    fallbackDepth: 0
                )
            } catch is CancellationError {
                return nil
            } catch {
                // Continue with the user's configured fallback providers.
            }
        }

        let decision = AIAvailabilityPolicy.decision(
            for: .userConfiguredRemote,
            regionContext: regionSnapshot.context
        )
        guard decision.isAllowed else { return nil }

        for (fallbackDepth, configuration) in routedProviders(for: .lyricsTranslation).enumerated() {
            let effectiveFallbackDepth = fallbackDepth + customFallbackOffset
            guard !configuration.generationModel
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  AIRegionRequestPolicy.canSendRemoteRequest(
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot,
                    configuration: configuration
                  ) else { continue }
            do {
                let engine = engine
                let regionContext = regionSnapshot.context
                let requestAuthorization = regionAuthorization(
                    for: regionSnapshot,
                    configuration: configuration
                )
                let translate: @Sendable (
                    (@Sendable (_ id: String, _ text: String) -> Void)?
                ) async throws -> [String: String] = { onTranslation in
                    try await engine.translateLyrics(
                        candidates,
                        targetLanguageCode: targetLanguageCode,
                        configuration: configuration,
                        regionContext: regionContext,
                        hasExplicitRemoteConsent: consent,
                        requestAuthorization: requestAuthorization,
                        onTranslation: onTranslation
                    )
                }
                let translations: [String: String]
                if let onStreamEvent {
                    translations = try await Self.forwardingProgress(
                        { report in try await translate { id, text in report((id, text)) } },
                        to: { [regionAvailability] line in
                            guard AIRegionRequestPolicy.canCommitRemoteResponse(
                                captured: regionSnapshot,
                                latest: regionAvailability.snapshot,
                                configuration: configuration
                            ) else { return }
                            onStreamEvent(.translation(id: line.0, text: line.1))
                        }
                    )
                } else {
                    translations = try await translate(nil)
                }
                guard AIRegionRequestPolicy.canCommitRemoteResponse(
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot,
                    configuration: configuration
                ), !translations.isEmpty else { continue }
                return AILyricsTranslationExecution(
                    translations: translations,
                    providerName: configuration.displayName,
                    fallbackDepth: effectiveFallbackDepth
                )
            } catch is CancellationError {
                return nil
            } catch {
                continue
            }
        }
        return nil
    }

    /// 给一组歌词原文生成罗马音：每 80 行一轮，先问内置 AI（选了它并同意过），不支持或出错再按
    /// 分工问自己的服务。哪一轮都没成的行不在结果里，调用方保留本机结果。
    func romanizeLyrics(_ texts: [String], languageCode: String) async -> AILyricsRomanizationExecution? {
        let regionSnapshot = regionAvailability.snapshot
        let consent = settingsStore.hasExplicitRemoteConsent
        guard consent || hasOnDeviceProvider(for: .lyricsRomanization) || isPrimuseRelayAvailable(for: .lyricsRomanization), !texts.isEmpty else { return nil }
        var seen = Set<String>()
        let unique = texts.filter { seen.insert($0).inserted }
        var romanized: [String: String] = [:]
        var providerName: String?
        let chunkSize = LyricRomanizationAIExchange.maximumLines
        for start in stride(from: 0, to: unique.count, by: chunkSize) {
            guard !Task.isCancelled else { return nil }
            let chunk = unique[start..<min(start + chunkSize, unique.count)]
            let lines = chunk.enumerated().map {
                LyricRomanizationAIExchange.Line(id: "l\($0.offset)", text: $0.element)
            }
            guard let answer = await romanizeLyricsChunk(
                lines,
                languageCode: languageCode,
                regionSnapshot: regionSnapshot,
                consent: consent
            ) else { continue }
            for line in lines {
                if let value = answer.byID[line.id] { romanized[line.text] = value }
            }
            providerName = providerName ?? answer.providerName
        }
        guard !romanized.isEmpty, let providerName else { return nil }
        return AILyricsRomanizationExecution(romanizedByText: romanized, providerName: providerName)
    }

    private func romanizeLyricsChunk(
        _ lines: [LyricRomanizationAIExchange.Line],
        languageCode: String,
        regionSnapshot: AIRegionSnapshot,
        consent: Bool
    ) async -> (byID: [String: String], providerName: String)? {
        if isPrimuseRelayAvailable(for: .lyricsRomanization), !isBuiltInRomanizationUnsupported {
            guard canUsePrimuseRelay(
                feature: .lyricsRomanization,
                captured: regionSnapshot,
                latest: regionAvailability.snapshot
            ) else { return nil }
            do {
                let byID = try await primuseRelayClient.romanizeLyrics(lines, sourceLanguageCode: languageCode)
                guard canUsePrimuseRelay(
                    feature: .lyricsRomanization,
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot
                ), !byID.isEmpty else { return nil }
                return (byID, primuseRelayProviderName)
            } catch is CancellationError {
                return nil
            } catch {
                if PrimuseAIRelayClient.isUnsupportedFeature(error) {
                    // 老版本中转没有这个接口：静默改用本机（或自己的服务），几个小时后再试。
                    builtInRomanizationUnsupportedAt = Date()
                    plog("🔤 Built-in AI has no lyrics romanization yet; falling back")
                }
            }
        }

        let decision = AIAvailabilityPolicy.decision(
            for: .userConfiguredRemote,
            regionContext: regionSnapshot.context
        )
        guard decision.isAllowed else { return nil }
        for configuration in routedProviders(for: .lyricsRomanization) {
            guard !configuration.generationModel
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  AIRegionRequestPolicy.canSendRemoteRequest(
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot,
                    configuration: configuration
                  ) else { continue }
            do {
                let byID = try await engine.romanizeLyrics(
                    lines,
                    sourceLanguageCode: languageCode,
                    configuration: configuration,
                    regionContext: regionSnapshot.context,
                    hasExplicitRemoteConsent: consent,
                    requestAuthorization: regionAuthorization(for: regionSnapshot, configuration: configuration)
                )
                guard AIRegionRequestPolicy.canCommitRemoteResponse(
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot,
                    configuration: configuration
                ), !byID.isEmpty else { continue }
                return (byID, configuration.displayName)
            } catch is CancellationError {
                return nil
            } catch {
                continue
            }
        }
        return nil
    }

    /// Whether tag cleanup has an AI service to ask: the built-in AI, or a
    /// user-configured provider with a generation model. Either way remote
    /// processing must be agreed to and the region must allow it.
    var isTagCleanupAvailable: Bool { isLibraryContentAvailable(for: .tagCleanup) }

    /// Tag cleanup has a service to ask and only the permission to send
    /// content is missing: the tidy-up page offers to turn it on in place.
    var tagCleanupNeedsRemoteConsent: Bool { libraryContentNeedsRemoteConsent(for: .tagCleanup) }

    /// A library-content feature (tag cleanup, discovery, intros, "for you"
    /// intents) has the service its route names, or a fallback, to ask.
    private func isLibraryContentAvailable(for feature: AIFeature) -> Bool {
        if hasOnDeviceProvider(for: feature) || isPrimuseRelayAvailable(for: feature) { return true }
        guard settingsStore.hasExplicitRemoteConsent else { return false }
        return canUseOwnProviders(for: feature, regionContext: regionAvailability.snapshot.context)
    }

    /// 有服务可问,只差一项同意:发送内容的授权,或者(只有内置 AI 可问时)内置 AI 的同意页。
    private func libraryContentNeedsRemoteConsent(for feature: AIFeature) -> Bool {
        if hasOnDeviceProvider(for: feature) || isPrimuseRelayAvailable(for: feature) { return false }
        let ownProviders = canUseOwnProviders(for: feature, regionContext: regionAvailability.snapshot.context)
        if !settingsStore.hasExplicitRemoteConsent {
            return isPrimuseRelaySelected(for: feature) || ownProviders
        }
        return needsBuiltInConsent(for: feature) && !ownProviders
    }

    /// Turns on sending content to AI services from a feature's own prompt,
    /// keeping every other stored setting as it is.
    func grantRemoteConsent() throws {
        guard !settingsStore.hasExplicitRemoteConsent else { return }
        try settingsStore.save(
            providerSet: settingsStore.providerSet,
            primuseRelayEnabled: settingsStore.primuseRelayEnabled,
            semanticSearchEnabled: settingsStore.semanticSearchEnabled,
            recommendationsEnabled: settingsStore.recommendationsEnabled,
            audioTranscriptionEnabled: settingsStore.audioTranscriptionEnabled,
            hasExplicitRemoteConsent: true,
            hasExplicitListeningContextConsent: settingsStore.hasExplicitListeningContextConsent,
            hasExplicitAudioUploadConsent: settingsStore.hasExplicitAudioUploadConsent
        )
    }

    /// 内置 AI 同意页上「允许发送精简听歌偏好」的开关:只改这一项,其余设置原样保留。
    /// 设置页开着时由 `adoptStoredConsent` 接过去,不会被它下一次保存写回旧值。
    func setListeningContextConsent(_ allowed: Bool) throws {
        var preferences = settingsStore.servicePreferences
        guard preferences.primuseListeningConsent != allowed else { return }
        preferences.primuseListeningConsent = allowed
        try settingsStore.save(
            providerSet: settingsStore.providerSet,
            primuseRelayEnabled: settingsStore.primuseRelayEnabled,
            servicePreferences: preferences,
            semanticSearchEnabled: settingsStore.semanticSearchEnabled,
            recommendationsEnabled: settingsStore.recommendationsEnabled,
            audioTranscriptionEnabled: settingsStore.audioTranscriptionEnabled,
            hasExplicitRemoteConsent: settingsStore.hasExplicitRemoteConsent,
            hasExplicitListeningContextConsent: settingsStore.hasExplicitListeningContextConsent,
            hasExplicitAudioUploadConsent: settingsStore.hasExplicitAudioUploadConsent
        )
    }

    /// 内置 AI 同意页上「允许上传音频」的开关:只改这一项,听歌识词的其它设置原样保留。
    /// 旧版本存在智能设置里的听歌识词设置先搬过来,免得这次保存把待搬的那份盖掉。
    func setAudioUploadConsent(_ allowed: Bool) throws {
        let store = lyricsTranscriptionSettingsStore
        store.adoptLegacySettingsIfNeeded(from: settingsStore)
        guard store.hasExplicitAudioUploadConsent != allowed else { return }
        try store.save(
            configuration: store.configuration,
            isEnabled: store.isEnabled,
            hasExplicitAudioUploadConsent: allowed,
            usesBuiltIn: store.usesBuiltIn,
            credentialMigrationCompleted: store.credentialMigrationCompleted
        )
    }

    func enableBuiltInIntelligence() throws {
        guard isBuiltInAIActive else { return }
        try settingsStore.save(
            providerSet: settingsStore.providerSet,
            primuseRelayEnabled: settingsStore.primuseRelayEnabled,
            semanticSearchEnabled: true,
            recommendationsEnabled: true,
            audioTranscriptionEnabled: settingsStore.audioTranscriptionEnabled,
            hasExplicitRemoteConsent: settingsStore.hasExplicitRemoteConsent,
            hasExplicitListeningContextConsent: settingsStore.hasExplicitListeningContextConsent,
            hasExplicitAudioUploadConsent: settingsStore.hasExplicitAudioUploadConsent
        )
    }

    func routedProviders(for feature: AIFeature) -> [AIRemoteProviderConfiguration] {
        let set = settingsStore.providerSet
        let primuse = asksBuiltInFirst(feature)
        if primuse && !set.fallbackEnabled { return [] }
        let localOnly = (feature == .recommendations || feature == .listeningMood) && !settingsStore.hasExplicitListeningContextConsent
        return set.routedProviders(for: feature).compactMap { provider in
            guard AppleIntelligenceRuntime.supportsOnCurrentPlatform(provider.backend) else { return nil }
            if primuse, provider.backend == .appleOnDevice,
               settingsStore.appleAvailability == .unavailable(.unsupportedDevice) { return nil }
            guard localOnly else { return provider }
            guard !primuse, provider.backend == .appleOnDevice else { return nil }
            var local = provider
            local.allowsPrivateCloudComputeFallback = false
            return local
        }
    }

    private func hasOnDeviceProvider(for feature: AIFeature) -> Bool {
        routedProviders(for: feature).contains {
            $0.backend == .appleOnDevice && !$0.generationModel.isEmpty
        }
    }

    private func canUseOwnProviders(for feature: AIFeature, regionContext: AIRegionContext) -> Bool {
        guard AIAvailabilityPolicy.decision(
            for: .userConfiguredRemote,
            regionContext: regionContext
        ).isAllowed else { return false }
        return routedProviders(for: feature).contains {
            !$0.generationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Asks for tag corrections batch by batch: the built-in AI first, then
    /// the listener's own services, as everywhere else. A batch nobody
    /// answers is skipped and counted, so a partial result is still usable.
    /// `onProgress` gets (batches done, batches total).
    func tagCleanupProposals(
        for songs: [TagCleanupSong],
        onProgress: @escaping @MainActor (Int, Int) -> Void
    ) async -> AITagCleanupExecution {
        var execution = AITagCleanupExecution()
        guard isTagCleanupAvailable, !songs.isEmpty else { return execution }
        let consent = settingsStore.hasExplicitRemoteConsent
        // Reasons come back in the language the review screen is shown in.
        let languageCode = Bundle.main.preferredLocalizations.first ?? "en"
        let currentYear = Calendar.current.component(.year, from: Date())
        let limited = Array(songs.prefix(TagCleanupAIExchange.maximumSongs))
        let batches = stride(from: 0, to: limited.count, by: TagCleanupAIExchange.batchSize).map {
            Array(limited[$0..<min($0 + TagCleanupAIExchange.batchSize, limited.count)])
        }
        var usesPrimuseRelay = isPrimuseRelayAvailable(for: .tagCleanup)
        onProgress(0, batches.count)
        for (index, batch) in batches.enumerated() {
            if Task.isCancelled { break }
            let regionSnapshot = regionAvailability.snapshot
            var answered = false

            if usesPrimuseRelay, canUsePrimuseRelay(
                feature: .tagCleanup,
                captured: regionSnapshot,
                latest: regionAvailability.snapshot
            ) {
                do {
                    let proposals = try await primuseRelayClient.tagCleanup(
                        batch,
                        languageCode: languageCode,
                        currentYear: currentYear
                    )
                    if canUsePrimuseRelay(
                        feature: .tagCleanup,
                        captured: regionSnapshot,
                        latest: regionAvailability.snapshot
                    ) {
                        execution.proposals += proposals
                        execution.providerName = execution.providerName ?? primuseRelayProviderName
                        answered = true
                    }
                } catch is CancellationError {
                    return execution
                } catch {
                    if Self.primuseRelayStopsTagCleanup(after: error) {
                        usesPrimuseRelay = false
                        execution.primuseRelayStopped = true
                    }
                }
            }

            if !answered, canUseOwnProviders(for: .tagCleanup, regionContext: regionSnapshot.context) {
                for configuration in routedProviders(for: .tagCleanup) {
                    guard !configuration.generationModel
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          AIRegionRequestPolicy.canSendRemoteRequest(
                            captured: regionSnapshot,
                            latest: regionAvailability.snapshot,
                            configuration: configuration
                          ) else { continue }
                    do {
                        let proposals = try await engine.proposeTagCleanup(
                            batch,
                            languageCode: languageCode,
                            currentYear: currentYear,
                            configuration: configuration,
                            regionContext: regionSnapshot.context,
                            hasExplicitRemoteConsent: consent,
                            requestAuthorization: regionAuthorization(
                                for: regionSnapshot,
                                configuration: configuration
                            )
                        )
                        guard AIRegionRequestPolicy.canCommitRemoteResponse(
                            captured: regionSnapshot,
                            latest: regionAvailability.snapshot,
                            configuration: configuration
                        ) else { continue }
                        execution.proposals += proposals
                        execution.providerName = execution.providerName ?? configuration.displayName
                        answered = true
                        break
                    } catch is CancellationError {
                        return execution
                    } catch {
                        continue
                    }
                }
            }
            if !answered { execution.failedBatches += 1 }
            onProgress(index + 1, batches.count)
        }
        return execution
    }

    /// Failures after which the built-in AI will not take the next batch
    /// either: today's allowance is spent, the service does not offer tag
    /// cleanup, or this device cannot sign in. A busy upstream, a bad answer
    /// or a batch refused for its content says nothing about the next one.
    nonisolated static func primuseRelayStopsTagCleanup(after error: Error) -> Bool {
        guard let relayError = error as? PrimuseAIRelayError else { return false }
        switch relayError {
        case .requestFailed(let statusCode, let code, _):
            if [
                "daily_quota_exhausted",
                "feature_quota_exhausted",
                "daily_request_limit_exhausted",
                "period_quota_exhausted",
            ].contains(code) { return true }
            return [400, 401, 403, 404, 501].contains(statusCode)
        case .invalidResponse, .responseTooLarge:
            return false
        case .unsupportedDevice, .credentialUnavailable, .credentialCorrupted,
             .credentialPersistenceFailed, .storeKitTransactionUnavailable,
             .storeKitTransactionUnverified, .storeKitAuthenticationCancelled:
            return true
        }
    }

    /// Whether new-song discovery has an AI service to ask. It sends the
    /// library's genre/artist/decade profile, so it takes the same consent
    /// as other library content (tag cleanup, semantic search).
    var isSongDiscoveryAvailable: Bool { isLibraryContentAvailable(for: .songDiscovery) }

    var songDiscoveryNeedsRemoteConsent: Bool { libraryContentNeedsRemoteConsent(for: .songDiscovery) }

    /// Real songs outside the library that fit its taste: the built-in AI
    /// first, then the listener's own services. The answer is validated
    /// and still has to be checked against the library by the caller.
    func discoverSongs(_ request: SongDiscoveryAIExchange.Request) async -> AISongDiscoveryOutcome {
        let currentYear = Calendar.current.component(.year, from: Date())
        let run = await runLibraryContentRequest(
            feature: .songDiscovery,
            label: "Song discovery",
            relay: { try await self.primuseRelayClient.songDiscovery(request, currentYear: currentYear) },
            custom: { configuration, snapshot, consent in
                try await self.engine.discoverSongs(
                    request,
                    currentYear: currentYear,
                    configuration: configuration,
                    regionContext: snapshot.context,
                    hasExplicitRemoteConsent: consent,
                    requestAuthorization: self.regionAuthorization(for: snapshot, configuration: configuration)
                )
            }
        )
        switch run {
        case .success(let suggestions, let providerName):
            return .success(AISongDiscoveryExecution(suggestions: suggestions, providerName: providerName))
        case .failure(let failure, let retryAt):
            return .failed(failure, retryAt: retryAt)
        }
    }

    var spokenChapterLimits: SpokenChapterGeneration.Limits {
        hasOnDeviceProvider(for: .spokenChapters) ? .onDevice : .standard
    }

    var spokenChapterCheckpointNamespace: String {
        let providers = routedProviders(for: .spokenChapters).map {
            [$0.id.uuidString, $0.backend.rawValue, $0.baseURL, $0.apiStyle.rawValue,
             $0.apiPathMode.rawValue, $0.generationModel, String($0.allowsPrivateCloudComputeFallback)]
        }
        return (try? SpokenChapterGenerator.fingerprint(
            [[String(isPrimuseRelaySelected(for: .spokenChapters))]] + providers
        )) ?? "unavailable"
    }

    var isSpokenChaptersAvailable: Bool { isLibraryContentAvailable(for: .spokenChapters) }
    var spokenChaptersNeedsRemoteConsent: Bool { libraryContentNeedsRemoteConsent(for: .spokenChapters) }

    func spokenChapters(_ request: SpokenChapterGeneration.Request) async throws -> SpokenChapterGeneration.Answer {
        try Task.checkCancellation()
        let result = await runLibraryContentRequest(
            feature: .spokenChapters, label: "Spoken chapters",
            relay: { try await self.primuseRelayClient.spokenChapters(request) },
            custom: { configuration, snapshot, consent in
                try await self.engine.spokenChapters(
                    request, configuration: configuration, regionContext: snapshot.context,
                    hasExplicitRemoteConsent: consent,
                    requestAuthorization: self.regionAuthorization(for: snapshot, configuration: configuration)
                )
            }
        )
        try Task.checkCancellation()
        switch result {
        case .success(let answer, _): return answer
        case .failure(let failure, let retryAt): throw SpokenChapterServiceFailure(failure: failure, retryAt: retryAt)
        }
    }

    /// Album/artist intros take the same consent and services as the other
    /// library-content requests.
    var isLibraryInsightAvailable: Bool { isLibraryContentAvailable(for: .libraryInsight) }

    var libraryInsightNeedsRemoteConsent: Bool { libraryContentNeedsRemoteConsent(for: .libraryInsight) }

    /// A short intro for one album or artist: the built-in AI first, then the
    /// listener's own services. An answer saying the AI does not know the
    /// album/artist is a success with `known == false`.
    func libraryInsight(_ request: LibraryInsightAIExchange.Request) async -> AILibraryInsightOutcome {
        await libraryInsight(request, skipsBuiltIn: false, onBuiltInFailure: { _ in })
    }

    /// 批量补简介问的一个。`skipsBuiltIn` 时只问自己的服务;`builtInStopped` 说明内置 AI
    /// 这次的失败后面也不会好(额度用完、不提供、这台设备用不了),后面的就别再先问它。
    func libraryInsightInBatch(
        _ request: LibraryInsightAIExchange.Request,
        skipsBuiltIn: Bool
    ) async -> (outcome: AILibraryInsightOutcome, builtInStopped: Bool) {
        var builtInStopped = false
        let outcome = await libraryInsight(request, skipsBuiltIn: skipsBuiltIn) { error in
            builtInStopped = Self.primuseRelayStopsTagCleanup(after: error)
        }
        return (outcome, builtInStopped)
    }

    /// 补简介会不会先问内置 AI(按智能设置里的分工)。
    var libraryInsightAsksBuiltIn: Bool { isPrimuseRelayAvailable(for: .libraryInsight) }

    /// 补简介能问的第一项自己的服务;没有能问的返回 nil。
    var libraryInsightOwnServiceName: String? {
        guard canUseOwnProviders(
            for: .libraryInsight,
            regionContext: regionAvailability.snapshot.context
        ) else { return nil }
        return routedProviders(for: .libraryInsight).first {
            !$0.generationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }?.displayName
    }

    /// 内置 AI 今天还剩多少简介额度;问不到(或还没同意)返回 nil。
    func libraryInsightBuiltInAllowance() async -> LibraryInsightBuiltInAllowance? {
        guard settingsStore.primuseAIEnabled, settingsStore.hasBuiltInAIConsent else { return nil }
        return await primuseRelayClient.libraryInsightAllowance()
    }

    private func libraryInsight(
        _ request: LibraryInsightAIExchange.Request,
        skipsBuiltIn: Bool,
        onBuiltInFailure: (Error) -> Void
    ) async -> AILibraryInsightOutcome {
        let run = await runLibraryContentRequest(
            feature: .libraryInsight,
            label: "Library insight",
            skipsBuiltIn: skipsBuiltIn,
            onBuiltInFailure: onBuiltInFailure,
            relay: { try await self.primuseRelayClient.libraryInsight(request) },
            custom: { configuration, snapshot, consent in
                try await self.engine.libraryInsight(
                    request,
                    configuration: configuration,
                    regionContext: snapshot.context,
                    hasExplicitRemoteConsent: consent,
                    requestAuthorization: self.regionAuthorization(for: snapshot, configuration: configuration)
                )
            }
        )
        switch run {
        case .success(let answer, let providerName):
            return .success(answer, providerName: providerName)
        case .failure(let failure, let retryAt):
            return .failed(failure, retryAt: retryAt)
        }
    }

    /// 听歌状态解读要发的是播放习惯（时长、时段、常听的艺人），所以除了发送内容的授权，
    /// 还要「发送听歌情况」那一项。
    var isListeningMoodAvailable: Bool {
        listeningAllowed(for: .listeningMood) && isLibraryContentAvailable(for: .listeningMood)
    }

    /// 有服务可问、只差授权：状态卡上就地给出开启的按钮。
    var listeningMoodNeedsConsent: Bool {
        let hasService = isPrimuseRelayAvailable(for: .listeningMood)
            || canUseOwnProviders(for: .listeningMood, regionContext: regionAvailability.snapshot.context)
        return hasService
            && (libraryContentNeedsRemoteConsent(for: .listeningMood) || !listeningAllowed(for: .listeningMood))
    }

    /// 状态卡上的「开启」：只补上这项功能要的两项授权，其余设置原样保留。
    func grantListeningMoodConsent() throws {
        if isPrimuseRelayAvailable(for: .listeningMood) { return try setListeningContextConsent(true) }
        guard !settingsStore.hasExplicitRemoteConsent || !settingsStore.hasExplicitListeningContextConsent else { return }
        try settingsStore.save(
            providerSet: settingsStore.providerSet,
            primuseRelayEnabled: settingsStore.primuseRelayEnabled,
            semanticSearchEnabled: settingsStore.semanticSearchEnabled,
            recommendationsEnabled: settingsStore.recommendationsEnabled,
            audioTranscriptionEnabled: settingsStore.audioTranscriptionEnabled,
            hasExplicitRemoteConsent: true,
            hasExplicitListeningContextConsent: true,
            hasExplicitAudioUploadConsent: settingsStore.hasExplicitAudioUploadConsent
        )
    }

    /// 最近 30 天的听歌状态：内置 AI 先，再是自己的服务。
    func listeningMood(_ request: ListeningMoodAIExchange.Request) async -> AIListeningMoodOutcome {
        guard listeningAllowed(for: .listeningMood) else {
            return .failed(listeningMoodNeedsConsent ? .needsConsent : .notConfigured)
        }
        let run = await runLibraryContentRequest(
            feature: .listeningMood,
            label: "Listening mood",
            relay: { try await self.primuseRelayClient.listeningMood(request) },
            custom: { configuration, snapshot, consent in
                try await self.engine.listeningMood(
                    request,
                    configuration: configuration,
                    regionContext: snapshot.context,
                    hasExplicitRemoteConsent: consent,
                    requestAuthorization: self.regionAuthorization(for: snapshot, configuration: configuration)
                )
            }
        )
        switch run {
        case .success(let answer, let providerName):
            return .success(answer, providerName: providerName)
        case .failure(let failure, let retryAt):
            return .failed(failure, retryAt: retryAt)
        }
    }

    private enum LibraryContentRun<Value: Sendable> {
        case success(Value, providerName: String)
        case failure(AILibraryContentFailure, retryAt: Date?)
    }

    /// The built-in AI first, then each of the listener's own services with a
    /// generation model, under the remote-content consent. The failure that
    /// is reported is the own service's when one was asked, else the relay's.
    private func runLibraryContentRequest<Value: Sendable>(
        feature: AIFeature,
        label: String,
        skipsBuiltIn: Bool = false,
        onBuiltInFailure: (Error) -> Void = { _ in },
        relay: () async throws -> Value,
        custom: (AIRemoteProviderConfiguration, AIRegionSnapshot, Bool) async throws -> Value
    ) async -> LibraryContentRun<Value> {
        guard isLibraryContentAvailable(for: feature), !libraryContentNeedsRemoteConsent(for: feature) else {
            return .failure(
                libraryContentNeedsRemoteConsent(for: feature) ? .needsConsent : .notConfigured,
                retryAt: nil
            )
        }
        let consent = settingsStore.hasExplicitRemoteConsent
        let regionSnapshot = regionAvailability.snapshot
        var relayError: Error?
        var customError: Error?

        if !skipsBuiltIn, isPrimuseRelayAvailable(for: feature), canUsePrimuseRelay(
            feature: feature,
            captured: regionSnapshot,
            latest: regionAvailability.snapshot
        ) {
            do {
                let value = try await relay()
                if canUsePrimuseRelay(
                    feature: feature,
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot
                ) {
                    return .success(value, providerName: primuseRelayProviderName)
                }
            } catch is CancellationError {
                return .failure(.failed(.upstream), retryAt: nil)
            } catch {
                relayError = error
                onBuiltInFailure(error)
                plog("🎵 \(label): built-in AI failed reason=\(AIRecommendationFallbackReason.classify(error)) unsupported=\(Self.primuseRelayDoesNotOfferFeature(error))")
            }
        }

        if canUseOwnProviders(for: feature, regionContext: regionSnapshot.context) {
            for configuration in routedProviders(for: feature) {
                guard !configuration.generationModel
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      AIRegionRequestPolicy.canSendRemoteRequest(
                        captured: regionSnapshot,
                        latest: regionAvailability.snapshot,
                        configuration: configuration
                      ) else { continue }
                do {
                    let value = try await custom(configuration, regionSnapshot, consent)
                    guard AIRegionRequestPolicy.canCommitRemoteResponse(
                        captured: regionSnapshot,
                        latest: regionAvailability.snapshot,
                        configuration: configuration
                    ) else { continue }
                    return .success(value, providerName: configuration.displayName)
                } catch is CancellationError {
                    return .failure(.failed(.upstream), retryAt: nil)
                } catch {
                    customError = error
                    plog("🎵 \(label): own service failed reason=\(AIRecommendationFallbackReason.classify(error))")
                }
            }
        }

        if let customError {
            return .failure(.failed(AIRecommendationFallbackReason.classify(customError)),
                            retryAt: (customError as? AppleIntelligenceQuotaFailure)?.resetDate)
        }
        if let relayError {
            if Self.primuseRelayDoesNotOfferFeature(relayError) {
                return .failure(.builtInNotOffered, retryAt: nil)
            }
            return .failure(
                .failed(AIRecommendationFallbackReason.classify(relayError)),
                retryAt: (relayError as? PrimuseAIRelayError)?.retryAt
            )
        }
        return .failure(.notConfigured, retryAt: nil)
    }

    /// The relay answers 404/501 for a path it does not serve (an older
    /// deployment), and 403 with these codes when the app or plan has not
    /// been given this feature.
    nonisolated static func primuseRelayDoesNotOfferFeature(_ error: Error) -> Bool {
        guard case .requestFailed(let statusCode, let code, _) = error as? PrimuseAIRelayError else {
            return false
        }
        return statusCode == 404 || statusCode == 501
            || ["feature_disabled", "feature_not_in_plan"].contains(code)
    }

    /// Whether "for you" intents can be curated by an AI service: the same
    /// library content and consent as tag cleanup.
    var isListeningIntentCurationAvailable: Bool { isLibraryContentAvailable(for: .listeningIntents) }

    /// Whether play figures may go along (listening context consent).
    var allowsListeningContextForCuration: Bool {
        guard asksBuiltInFirst(.listeningIntents) else { return settingsStore.hasExplicitListeningContextConsent }
        return settingsStore.servicePreferences.primuseListeningConsent
            && (!settingsStore.providerSet.fallbackEnabled || settingsStore.hasExplicitListeningContextConsent)
    }

    /// Chosen and named "for you" intents: the built-in AI first, then the
    /// listener's own services. Any failure is the cue to keep the device's
    /// own intents, never an error to show.
    func curateListeningIntents(_ request: ListeningIntentAIExchange.Request) async -> AIListeningIntentOutcome {
        guard isListeningIntentCurationAvailable else { return .unavailable() }
        let consent = settingsStore.hasExplicitRemoteConsent
        let regionSnapshot = regionAvailability.snapshot
        var relayRetryAt: Date?

        if isPrimuseRelayAvailable(for: .listeningIntents), canUsePrimuseRelay(
            feature: .listeningIntents,
            captured: regionSnapshot,
            latest: regionAvailability.snapshot
        ) {
            do {
                let drafts = try await primuseRelayClient.listeningIntents(request)
                if !drafts.isEmpty, canUsePrimuseRelay(
                    feature: .listeningIntents,
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot
                ) {
                    return .success(AIListeningIntentExecution(drafts: drafts, providerName: primuseRelayProviderName))
                }
            } catch is CancellationError {
                return .unavailable()
            } catch {
                relayRetryAt = (error as? PrimuseAIRelayError)?.retryAt
                plog("🎯 Listening intents: built-in AI failed reason=\(AIRecommendationFallbackReason.classify(error)) unsupported=\(Self.primuseRelayDoesNotOfferFeature(error))")
            }
        }

        if canUseOwnProviders(for: .listeningIntents, regionContext: regionSnapshot.context) {
            for configuration in routedProviders(for: .listeningIntents) {
                guard !configuration.generationModel
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      AIRegionRequestPolicy.canSendRemoteRequest(
                        captured: regionSnapshot,
                        latest: regionAvailability.snapshot,
                        configuration: configuration
                      ) else { continue }
                do {
                    let drafts = try await engine.curateListeningIntents(
                        request,
                        configuration: configuration,
                        regionContext: regionSnapshot.context,
                        hasExplicitRemoteConsent: consent,
                        requestAuthorization: regionAuthorization(
                            for: regionSnapshot,
                            configuration: configuration
                        )
                    )
                    guard !drafts.isEmpty, AIRegionRequestPolicy.canCommitRemoteResponse(
                        captured: regionSnapshot,
                        latest: regionAvailability.snapshot,
                        configuration: configuration
                    ) else { continue }
                    return .success(AIListeningIntentExecution(drafts: drafts, providerName: configuration.displayName))
                } catch is CancellationError {
                    return .unavailable()
                } catch {
                    plog("🎯 Listening intents: own service failed reason=\(AIRecommendationFallbackReason.classify(error))")
                }
            }
        }
        return .unavailable(retryAt: relayRetryAt)
    }

    /// `reuseSlot` 是哪一处推荐(`AIRecommendationReusePolicy.slotKey`):给了就在刷新间隔内
    /// 沿用这一处上次的结果,问到新结果也记在这一处。翻页追加、生成歌单不给。
    /// `refreshInterval` 是这一处自己的刷新档位(资料库各场景可单独设),nil 时用「智能」设置里的。
    func recommendationOutcome(
        for request: AIRecommendationRequest,
        forceRefresh: Bool = false,
        reuseSlot: String? = nil,
        refreshInterval: AIRecommendationRefreshInterval? = nil,
        onStreamEvent: ((AIRecommendationStreamEvent) -> Void)? = nil
    ) async -> AIRecommendationOutcome {
        let regionSnapshot = regionAvailability.snapshot
        guard isPersonalizedRecommendationsConfigured,
              !request.candidates.isEmpty else { return .unavailable }
        if !forceRefresh,
           let cached = cachedRecommendationOutcome(
               for: request,
               reuseSlot: reuseSlot,
               refreshInterval: refreshInterval
           ) {
            return cached
        }

        let now = ProcessInfo.processInfo.systemUptime
        var lastEmptyProvider: (name: String, fallbackDepth: Int)?
        var failures = AIRecommendationFailureTally()
        var customFallbackOffset = 0
        var streamedSelections: [AIRecommendationSelection] = []
        var streamedSelectionIDs = Set<String>()

        if isPrimuseRelayAvailable(for: .recommendations) {
            guard canUsePrimuseRelay(
                feature: .recommendations,
                captured: regionSnapshot,
                latest: regionAvailability.snapshot
            ) else {
                return .failed(primuseRelayFallbackReason(
                    feature: .recommendations,
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot
                ))
            }
            customFallbackOffset = 1
            let cacheKey = PrimuseRelayRecommendationCacheKey(
                request: request,
                regionRevision: regionSnapshot.revision
            )
            let relayStartedAt = ProcessInfo.processInfo.systemUptime
            do {
                let plan: AIRecommendationPlan
                if let onStreamEvent {
                    var completedPlan: AIRecommendationPlan?
                    for try await event in await primuseRelayClient.recommendationEvents(request) {
                        try Task.checkCancellation()
                        guard canUsePrimuseRelay(
                            feature: .recommendations,
                            captured: regionSnapshot,
                            latest: regionAvailability.snapshot
                        ) else {
                            return .failed(primuseRelayFallbackReason(
                                feature: .recommendations,
                                captured: regionSnapshot,
                                latest: regionAvailability.snapshot
                            ))
                        }
                        switch event {
                        case .reset:
                            if streamedSelections.isEmpty {
                                onStreamEvent(event)
                            }
                        case .selection(let selection):
                            guard streamedSelectionIDs.insert(selection.itemID).inserted else {
                                continue
                            }
                            streamedSelections.append(selection)
                            onStreamEvent(event)
                        case .completed(let value):
                            completedPlan = Self.mergingStreamedRecommendations(
                                streamedSelections,
                                into: value,
                                for: request
                            )
                        }
                    }
                    guard let completedPlan else {
                        throw PrimuseAIRelayError.invalidResponse
                    }
                    plan = completedPlan
                } else {
                    plan = try await primuseRelayRecommendationCoordinator
                        .recommendations(request)
                }
                guard canUsePrimuseRelay(
                    feature: .recommendations,
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot
                ) else {
                    return .failed(primuseRelayFallbackReason(
                        feature: .recommendations,
                        captured: regionSnapshot,
                        latest: regionAvailability.snapshot
                    ))
                }
                guard !plan.selections.isEmpty else {
                    lastEmptyProvider = (primuseRelayProviderName, 0)
                    throw PrimuseAIRelayError.invalidResponse
                }
                primuseRelayRecommendationCache[cacheKey] = RecommendationCacheEntry(
                    plan: plan,
                    createdAt: now
                )
                if primuseRelayRecommendationCache.count > Self.recommendationCacheLimit,
                   let oldestKey = primuseRelayRecommendationCache.min(by: {
                       $0.value.createdAt < $1.value.createdAt
                   })?.key {
                    primuseRelayRecommendationCache[oldestKey] = nil
                }
                rememberRecommendation(
                    plan,
                    providerName: primuseRelayProviderName,
                    fallbackDepth: 0,
                    route: Self.builtInRecommendationRoute,
                    request: request,
                    slot: reuseSlot
                )
                logRecommendationAttempt(
                    request,
                    via: Self.builtInRecommendationLogRoute,
                    startedAt: relayStartedAt,
                    streamed: streamedSelections.count,
                    plan: plan
                )
                return .success(AIRecommendationExecution(
                    plan: plan,
                    providerName: primuseRelayProviderName,
                    fallbackDepth: 0,
                    resolvedScene: request.scene,
                    isCached: false
                ))
            } catch is CancellationError {
                return .failed(.upstream)
            } catch {
                failures.note(error)
                logRecommendationAttempt(
                    request,
                    via: Self.builtInRecommendationLogRoute,
                    startedAt: relayStartedAt,
                    streamed: streamedSelections.count,
                    error: error
                )
                if !Task.isCancelled, !streamedSelections.isEmpty,
                   canUsePrimuseRelay(
                    feature: .recommendations,
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot
                   ) {
                    let partial = AIRecommendationPlan(
                        selections: streamedSelections,
                        isPartial: true
                    ).normalized(for: request)
                    if !partial.selections.isEmpty {
                        primuseRelayRecommendationCache[cacheKey] = RecommendationCacheEntry(
                            plan: partial,
                            createdAt: now
                        )
                        if primuseRelayRecommendationCache.count > Self.recommendationCacheLimit,
                           let oldestKey = primuseRelayRecommendationCache.min(by: {
                               $0.value.createdAt < $1.value.createdAt
                           })?.key {
                            primuseRelayRecommendationCache[oldestKey] = nil
                        }
                        rememberRecommendation(
                            partial,
                            providerName: primuseRelayProviderName,
                            fallbackDepth: 0,
                            route: Self.builtInRecommendationRoute,
                            request: request,
                            slot: reuseSlot
                        )
                        logRecommendationAttempt(
                            request,
                            via: Self.builtInRecommendationLogRoute,
                            startedAt: relayStartedAt,
                            streamed: streamedSelections.count,
                            plan: partial
                        )
                        return .success(AIRecommendationExecution(
                            plan: partial,
                            providerName: primuseRelayProviderName,
                            fallbackDepth: 0,
                            resolvedScene: request.scene,
                            isCached: false
                        ))
                    }
                }
                // A user-configured provider remains available as a fallback.
            }
        }

        let providers = routedProviders(for: .recommendations).filter {
            !$0.generationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && AIProviderRegionPolicy.allows(
                    configuration: $0,
                    region: regionSnapshot.context.region,
                    purpose: .generation
                )
        }
        for (fallbackDepth, configuration) in providers.enumerated() {
            let effectiveFallbackDepth = fallbackDepth + customFallbackOffset
            guard AIRegionRequestPolicy.canSendRemoteRequest(
                captured: regionSnapshot,
                latest: regionAvailability.snapshot,
                configuration: configuration
            ) else { return .failed(.regionRestricted) }
            let cacheKey = RecommendationCacheKey(
                profileID: configuration.id,
                baseURL: configuration.baseURL,
                model: configuration.generationModel,
                apiStyle: configuration.apiStyle,
                apiPathMode: configuration.apiPathMode,
                authenticationStyle: configuration.authenticationStyle,
                request: request,
                regionRevision: regionSnapshot.revision
            )
            if !forceRefresh,
               let cached = recommendationCache[cacheKey],
               now - cached.createdAt <= Self.recommendationCacheLifetime {
                return .success(AIRecommendationExecution(
                    plan: cached.plan,
                    providerName: configuration.displayName,
                    fallbackDepth: effectiveFallbackDepth,
                    resolvedScene: request.scene,
                    isCached: true
                ))
            }

            let providerStartedAt = ProcessInfo.processInfo.systemUptime
            let providerRoute = Self.recommendationLogRoute(for: configuration, request: request)
            do {
                let engine = engine
                let regionContext = regionSnapshot.context
                let hasConsent = settingsStore.hasExplicitListeningContextConsent
                let requestAuthorization = regionAuthorization(
                    for: regionSnapshot,
                    configuration: configuration
                )
                let recommend: @Sendable (
                    (@Sendable (AIRecommendationSelection) -> Void)?
                ) async throws -> AIRecommendationPlan = { onSelection in
                    try await engine.recommendations(
                        request,
                        configuration: configuration,
                        regionContext: regionContext,
                        hasExplicitListeningContextConsent: hasConsent,
                        requestAuthorization: requestAuthorization,
                        onSelection: onSelection
                    )
                }
                let providerPlan: AIRecommendationPlan
                if let onStreamEvent {
                    providerPlan = try await Self.forwardingProgress(
                        { report in try await recommend(report) },
                        to: { [regionAvailability] selection in
                            guard AIRegionRequestPolicy.canCommitRemoteResponse(
                                captured: regionSnapshot,
                                latest: regionAvailability.snapshot,
                                configuration: configuration
                            ), streamedSelectionIDs.insert(selection.itemID).inserted else { return }
                            streamedSelections.append(selection)
                            onStreamEvent(.selection(selection))
                        }
                    )
                } else {
                    providerPlan = try await recommend(nil)
                }
                let plan = Self.mergingStreamedRecommendations(
                    streamedSelections,
                    into: providerPlan,
                    for: request
                )
                guard AIRegionRequestPolicy.canCommitRemoteResponse(
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot,
                    configuration: configuration
                ) else { return .failed(.regionRestricted) }
                logRecommendationAttempt(
                    request,
                    via: providerRoute,
                    startedAt: providerStartedAt,
                    streamed: streamedSelections.count,
                    plan: plan
                )
                guard !plan.selections.isEmpty else {
                    lastEmptyProvider = (configuration.displayName, effectiveFallbackDepth)
                    continue
                }
                storeOwnRecommendation(plan, for: cacheKey, createdAt: now)
                rememberRecommendation(
                    plan,
                    providerName: configuration.displayName,
                    fallbackDepth: effectiveFallbackDepth,
                    route: Self.recommendationRoute(for: configuration),
                    request: request,
                    slot: reuseSlot
                )
                return .success(AIRecommendationExecution(
                    plan: plan,
                    providerName: configuration.displayName,
                    fallbackDepth: effectiveFallbackDepth,
                    resolvedScene: request.scene,
                    isCached: false
                ))
            } catch is CancellationError {
                return .failed(.upstream)
            } catch {
                failures.note(error)
                logRecommendationAttempt(
                    request,
                    via: providerRoute,
                    startedAt: providerStartedAt,
                    streamed: streamedSelections.count,
                    error: error
                )
                // 写到一半超时或断开:已经一首首出来的留下,和内置 AI 一样算一份不完整的结果,
                // 不再整份作废(AI 歌单预览里的歌一闪就没了,也存不了)。
                if !Task.isCancelled, !streamedSelections.isEmpty,
                   AIRegionRequestPolicy.canCommitRemoteResponse(
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot,
                    configuration: configuration
                   ) {
                    let partial = AIRecommendationPlan(
                        selections: streamedSelections,
                        isPartial: true
                    ).normalized(for: request)
                    if !partial.selections.isEmpty {
                        storeOwnRecommendation(partial, for: cacheKey, createdAt: now)
                        rememberRecommendation(
                            partial,
                            providerName: configuration.displayName,
                            fallbackDepth: effectiveFallbackDepth,
                            route: Self.recommendationRoute(for: configuration),
                            request: request,
                            slot: reuseSlot
                        )
                        logRecommendationAttempt(
                            request,
                            via: providerRoute,
                            startedAt: providerStartedAt,
                            streamed: streamedSelections.count,
                            plan: partial
                        )
                        return .success(AIRecommendationExecution(
                            plan: partial,
                            providerName: configuration.displayName,
                            fallbackDepth: effectiveFallbackDepth,
                            resolvedScene: request.scene,
                            isCached: false
                        ))
                    }
                }
                continue
            }
        }
        if let lastEmptyProvider {
            return .empty(
                providerName: lastEmptyProvider.name,
                fallbackDepth: lastEmptyProvider.fallbackDepth
            )
        }
        let shown = failures.shown
        let shownKind = shown.detail?.kind.rawValue ?? "-"
        let shownStatus = shown.detail?.httpStatus.map { String($0) } ?? "-"
        plog("AI recommendations gave up reason=\(shown.reason) kind=\(shownKind) http=\(shownStatus) providers=\(providers.count) builtIn=\(customFallbackOffset == 1)")
        return .failed(shown.reason, retryAt: failures.retryAt, detail: shown.detail)
    }

    private func storeOwnRecommendation(
        _ plan: AIRecommendationPlan,
        for key: RecommendationCacheKey,
        createdAt: TimeInterval
    ) {
        recommendationCache[key] = RecommendationCacheEntry(plan: plan, createdAt: createdAt)
        if recommendationCache.count > Self.recommendationCacheLimit,
           let oldestKey = recommendationCache.min(by: {
               $0.value.createdAt < $1.value.createdAt
           })?.key {
            recommendationCache[oldestKey] = nil
        }
    }

    /// 日志里怎么称呼自己的服务:名字、模型、协议、是否自托管和这次的限时。名字是用户自己
    /// 填的,像地址或带 @ 的(可能夹着账号)就只写 custom;不写地址和密钥。
    private static func recommendationLogRoute(
        for configuration: AIRemoteProviderConfiguration,
        request: AIRecommendationRequest
    ) -> String {
        let trimmed = configuration.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty || trimmed.contains("://") || trimmed.contains("@")
            ? "custom"
            : String(trimmed.prefix(32)).replacingOccurrences(of: "\"", with: "'")
        let timeout = configuration
            .forGeneration(atLeast: AIRecommendationTimeoutPolicy.generationFloor(for: request))
            .requestTimeout
        let protocolName = configuration.backend == .remote
            ? configuration.apiStyle.rawValue
            : configuration.backend.rawValue
        let selfHosted = configuration.backend == .remote
            && AISelfHostedEndpointPolicy.isSelfHosted(configuration: configuration)
        return "own provider=\"\(name)\" model=\(configuration.generationModel) style=\(protocolName) selfHosted=\(selfHosted) timeout=\(Int(timeout))s"
    }

    /// 推荐问了一次的结果写进日志,失败时写清楚是超时、被拒还是网络不通。只写条数、字数、
    /// 状态码这类数字,不写密钥、地址和提示词原文。
    private func logRecommendationAttempt(
        _ request: AIRecommendationRequest,
        via route: String,
        startedAt: TimeInterval,
        streamed: Int,
        plan: AIRecommendationPlan? = nil,
        error: Error? = nil
    ) {
        let elapsed = String(format: "%.1f", max(0, ProcessInfo.processInfo.systemUptime - startedAt))
        let compactIDs = route != Self.builtInRecommendationLogRoute
        let kilobytes = String(
            format: "%.1f",
            Double(request.approximateBodyBytes(compactIDs: compactIDs)) / 1_024
        )
        let shape = "scene=\(request.scene.rawValue) intent=\(request.intent?.count ?? 0)ch "
            + "candidates=\(request.candidates.count) albums=\(request.albumCandidates.count) "
            + "want=\(request.maximumResults)/\(request.minimumResults) bytes≈\(kilobytes)KB"
        guard let error else {
            let picks = plan?.selections.count ?? 0
            let partial = plan?.isPartial ?? false
            plog("AI recommendations ok via=\(route) picks=\(picks) partial=\(partial) streamed=\(streamed) elapsed=\(elapsed)s \(shape)")
            return
        }
        let detail = AIRecommendationFailureDetail(error)
        let reason = AIRecommendationFallbackReason.classify(error)
        let http = detail.httpStatus.map { String($0) } ?? "-"
        let url = detail.urlErrorCode.map { String($0) } ?? "-"
        plog("AI recommendations failed via=\(route) reason=\(reason) kind=\(detail.kind.rawValue) error=\(detail.summary) http=\(http) url=\(url) code=\(detail.relayCode ?? "-") streamed=\(streamed) elapsed=\(elapsed)s \(shape)")
    }

    /// Runs a provider call whose progress callback fires off the main actor,
    /// delivering that progress here in order before the result is returned.
    private static func forwardingProgress<Progress: Sendable, Value: Sendable>(
        _ operation: @escaping @Sendable (@escaping @Sendable (Progress) -> Void) async throws -> Value,
        to receive: (Progress) -> Void
    ) async throws -> Value {
        let (stream, continuation) = AsyncStream.makeStream(of: Progress.self)
        let producer = Task {
            defer { continuation.finish() }
            return try await operation { continuation.yield($0) }
        }
        return try await withTaskCancellationHandler {
            for await progress in stream { receive(progress) }
            return try await producer.value
        } onCancel: {
            producer.cancel()
        }
    }

    nonisolated static func mergingStreamedRecommendations(
        _ streamed: [AIRecommendationSelection],
        into completed: AIRecommendationPlan,
        for request: AIRecommendationRequest
    ) -> AIRecommendationPlan {
        guard !streamed.isEmpty else { return completed }
        var seen = Set<String>()
        var selections: [AIRecommendationSelection] = []
        // Songs and albums share one key space (`itemID`); `normalized` below
        // caps each kind at its own limit.
        for selection in streamed + completed.selections
        where seen.insert(selection.itemID).inserted {
            selections.append(selection)
        }
        let merged = AIRecommendationPlan(
            summary: completed.summary,
            selections: selections,
            isPartial: completed.isPartial
        ).normalized(for: request)
        return merged.selections.isEmpty ? completed : merged
    }

    func cachedRecommendationOutcome(
        for request: AIRecommendationRequest,
        reuseSlot: String? = nil,
        refreshInterval: AIRecommendationRefreshInterval? = nil
    ) -> AIRecommendationOutcome? {
        let regionSnapshot = regionAvailability.snapshot
        guard isPersonalizedRecommendationsConfigured,
              !request.candidates.isEmpty else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        var customFallbackOffset = 0
        if isPrimuseRelayAvailable(for: .recommendations) {
            customFallbackOffset = 1
            let key = PrimuseRelayRecommendationCacheKey(
                request: request,
                regionRevision: regionSnapshot.revision
            )
            if let cached = primuseRelayRecommendationCache[key],
               now - cached.createdAt <= Self.recommendationCacheLifetime {
                return .success(AIRecommendationExecution(
                    plan: cached.plan,
                    providerName: primuseRelayProviderName,
                    fallbackDepth: 0,
                    resolvedScene: request.scene,
                    isCached: true
                ))
            }
        }
        let providers = routedProviders(for: .recommendations).filter {
            !$0.generationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && AIProviderRegionPolicy.allows(
                    configuration: $0,
                    region: regionSnapshot.context.region,
                    purpose: .generation
                )
        }
        for (fallbackDepth, configuration) in providers.enumerated() {
            let effectiveFallbackDepth = fallbackDepth + customFallbackOffset
            let key = RecommendationCacheKey(
                profileID: configuration.id,
                baseURL: configuration.baseURL,
                model: configuration.generationModel,
                apiStyle: configuration.apiStyle,
                apiPathMode: configuration.apiPathMode,
                authenticationStyle: configuration.authenticationStyle,
                request: request,
                regionRevision: regionSnapshot.revision
            )
            guard let cached = recommendationCache[key],
                  now - cached.createdAt <= Self.recommendationCacheLifetime else {
                continue
            }
            return .success(AIRecommendationExecution(
                plan: cached.plan,
                providerName: configuration.displayName,
                fallbackDepth: effectiveFallbackDepth,
                resolvedScene: request.scene,
                isCached: true
            ))
        }
        if let reuseSlot,
           let entry = recommendationReuseStore.entry(for: reuseSlot),
           let plan = AIRecommendationReusePolicy.reusablePlan(
               entry,
               for: request,
               routes: recommendationRoutes(providers: providers),
               interval: refreshInterval.map { resolvedRecommendationRefreshInterval($0) }
                   ?? recommendationRefreshInterval,
               now: Date()
           ) {
            return .success(AIRecommendationExecution(
                plan: plan,
                providerName: entry.providerName,
                fallbackDepth: entry.fallbackDepth,
                resolvedScene: entry.scene,
                isCached: true
            ))
        }
        return nil
    }

    /// 智能推荐实际的刷新档位:设置里选的,「自动」按这时谁先回答换算。
    var recommendationRefreshInterval: AIRecommendationRefreshInterval {
        AIRecommendationRefreshInterval.stored(
            recommendationReuseStore.defaults.string(forKey: AIRecommendationRefreshInterval.storageKey)
        ).resolved(usesBuiltIn: isPrimuseRelayAvailable(for: .recommendations))
    }

    /// 某一档实际是多久:「自动」按这时谁先回答换算,其余原样。
    func resolvedRecommendationRefreshInterval(
        _ interval: AIRecommendationRefreshInterval
    ) -> AIRecommendationRefreshInterval {
        interval.resolved(usesBuiltIn: isPrimuseRelayAvailable(for: .recommendations))
    }

    /// 「自动」此刻相当于哪一档,设置里写在选项上。
    var automaticRecommendationRefreshInterval: AIRecommendationRefreshInterval {
        AIRecommendationRefreshInterval.automatic
            .resolved(usesBuiltIn: isPrimuseRelayAvailable(for: .recommendations))
    }

    private static func recommendationRoute(for configuration: AIRemoteProviderConfiguration) -> String {
        "provider:\(configuration.id.uuidString):\(configuration.generationModel):\(configuration.baseURL)"
    }

    /// 此刻还能给推荐的服务;别的服务给的旧结果不沿用。
    private func recommendationRoutes(providers: [AIRemoteProviderConfiguration]) -> Set<String> {
        var routes = Set(providers.map(Self.recommendationRoute(for:)))
        if isPrimuseRelayAvailable(for: .recommendations) {
            routes.insert(Self.builtInRecommendationRoute)
        }
        return routes
    }

    private func rememberRecommendation(
        _ plan: AIRecommendationPlan,
        providerName: String,
        fallbackDepth: Int,
        route: String,
        request: AIRecommendationRequest,
        slot: String?
    ) {
        guard let slot else { return }
        recommendationReuseStore.store(
            AIRecommendationReuseEntry(
                plan: plan,
                providerName: providerName,
                fallbackDepth: fallbackDepth,
                route: route,
                scene: request.scene,
                createdAt: Date()
            ),
            for: slot
        )
    }

    func transcribeAudio(
        at audioFileURL: URL,
        mimeType: String,
        displayName: String,
        duration: TimeInterval,
        usesBuiltIn: Bool,
        customVocabulary: [String] = []
    ) async -> AIAudioTranscriptionOutcome {
        if usesBuiltIn {
            return await transcribeAudioWithBuiltIn(at: audioFileURL, duration: duration)
        }
        let regionSnapshot = regionAvailability.snapshot
        let configuration = await resolvedLyricsTranscriptionConfiguration()
        let decision = regionAvailability.remoteProviderDecision
        guard lyricsTranscriptionSettingsStore.isEnabled,
              AIAudioTranscriptionPolicy.supports(configuration: configuration),
              AIAudioTranscriptionPolicy.supportsInput(mimeType: mimeType),
              AIProviderRegionPolicy.allows(
                  configuration: configuration,
                  region: regionSnapshot.context.region,
                  purpose: .generation
              ),
              lyricsTranscriptionSettingsStore.hasExplicitAudioUploadConsent,
              lyricsTranscriptionCredentialAvailable,
              decision.isAllowed,
              (!decision.requiresExplicitConsent
                  || lyricsTranscriptionSettingsStore.hasExplicitAudioUploadConsent),
              duration <= 0 || duration <= AIAudioTranscriptionPolicy.maximumDuration else {
            return .unavailable
        }
        let request = AIAudioTranscriptionRequest(
            audioFileURL: audioFileURL,
            mimeType: mimeType,
            displayName: displayName,
            customVocabulary: customVocabulary
        )
        guard AIRegionRequestPolicy.canSendRemoteRequest(
            captured: regionSnapshot,
            latest: regionAvailability.snapshot,
            configuration: configuration
        ) else { return .failed }
        do {
            let result = try await engine.transcribeAudio(
                request,
                configuration: configuration,
                regionContext: regionSnapshot.context,
                hasExplicitAudioUploadConsent: lyricsTranscriptionSettingsStore
                    .hasExplicitAudioUploadConsent,
                requestAuthorization: regionAuthorization(
                    for: regionSnapshot,
                    configuration: configuration
                )
            )
            guard AIRegionRequestPolicy.canCommitRemoteResponse(
                captured: regionSnapshot,
                latest: regionAvailability.snapshot,
                configuration: configuration
            ) else { return .failed }
            return .success(AIAudioTranscriptionExecution(
                result: result,
                providerName: configuration.displayName,
                fallbackDepth: 0
            ))
        } catch {
            return .providerFailure(for: error)
        }
    }

    /// 内置 AI:先在本机转成 22.05 kHz、48 kbps 的 M4A(能播的格式都能转),
    /// 整份交给中转;中转从文件里读时长、按首扣套餐次数。临时文件用完即删。
    private func transcribeAudioWithBuiltIn(
        at audioFileURL: URL,
        duration: TimeInterval
    ) async -> AIAudioTranscriptionOutcome {
        #if os(tvOS)
        return .unavailable
        #else
        let regionSnapshot = regionAvailability.snapshot
        guard lyricsTranscriptionSettingsStore.isEnabled,
              lyricsTranscriptionSettingsStore.hasExplicitAudioUploadConsent,
              isBuiltInTranscriptionReady else {
            return .unavailable
        }
        guard duration <= 0 || duration <= AIAudioTranscriptionPolicy.builtInMaximumDuration else {
            return .tooLong
        }
        let compact: OfflineAudioCompactor.Output
        do {
            compact = try await OfflineAudioCompactor.encodeForTranscription(
                original: audioFileURL,
                expectedDuration: duration > 0 ? duration : nil
            )
        } catch is CancellationError {
            return .failed
        } catch {
            plog("[transcription] encode failed: \(error)")
            return .failed
        }
        defer { try? FileManager.default.removeItem(at: compact.url) }
        guard compact.byteCount <= Int64(AIAudioTranscriptionPolicy.builtInMaximumUploadBytes) else {
            return .tooLong
        }
        guard regionSnapshot == regionAvailability.snapshot,
              lyricsTranscriptionSettingsStore.hasExplicitAudioUploadConsent,
              isBuiltInTranscriptionReady else {
            return .failed
        }
        do {
            let result = try await primuseRelayClient.transcribeAudio(fileURL: compact.url)
            guard regionSnapshot == regionAvailability.snapshot else { return .failed }
            return .success(AIAudioTranscriptionExecution(
                result: result,
                providerName: String(localized: "ai_primuse_relay_name"),
                fallbackDepth: 0
            ))
        } catch is CancellationError {
            return .failed
        } catch let error as PrimuseAIRelayError {
            guard case .requestFailed(let statusCode, let code, _) = error else { return .providerFailure(for: error) }
            plog("[transcription] built-in AI refused: \(statusCode) \(code)")
            switch code {
            case "feature_quota_exhausted", "daily_request_limit_exhausted", "daily_quota_exhausted":
                return .limitReached
            case "period_quota_exhausted":
                return .monthlyLimitReached
            case "audio_too_long", "request_too_large":
                return .tooLong
            case "feature_not_in_plan":
                // 当前套餐没有听歌识词:入口收起来,设置里说明原因,自己的密钥照常能用。
                builtInTranscriptionOffered = false
                builtInTranscriptionNotInPlan = true
                builtInTranscriptionCheckedAt = Date()
                return .notInPlan
            case "feature_disabled", "feature_unavailable", "route_not_found":
                // 后台撤了转写模型:入口先收起来,下次问到开放再出现。
                builtInTranscriptionOffered = false
                builtInTranscriptionCheckedAt = Date()
                return .unavailable
            default:
                return .providerFailure(for: error)
            }
        } catch {
            return .providerFailure(for: error)
        }
        #endif
    }

    // MARK: - 文稿生成(#314)

    /// 文稿生成里「内置智能」「自己的 Google 密钥」两条路现在能不能走,不能时差在哪一步。
    enum TranscriptGenerationCloudState: Equatable {
        case ready
        /// 内置 AI 关着或还没同意使用条款。
        case builtInAIOff
        case deviceUnsupported
        case regionRestricted
        /// 后台没给文稿生成配转写模型,或还没问到。
        case notOffered
        case notInPlan
        /// 「听歌识词」里还没设好 Google 密钥和转写模型。
        case ownKeyNotConfigured
    }

    /// 问一次内置 AI 有没有开放文稿生成、当前套餐有没有;半小时内问过就不再问(`force` 除外)。
    func refreshBuiltInTranscriptGenerationOffer(force: Bool = false) async {
        guard settingsStore.primuseAIEnabled, settingsStore.hasBuiltInAIConsent,
              PrimuseAIRelayClient.isSupportedOnCurrentDevice else { return }
        if !force, let checkedAt = builtInTranscriptGenerationCheckedAt,
           Date().timeIntervalSince(checkedAt) < 30 * 60 {
            return
        }
        guard let offered = await primuseRelayClient.isTranscriptGenerationOffered() else { return }
        var inPlan = true
        if offered, let planned = await primuseRelayClient.isTranscriptGenerationInPlan() {
            inPlan = planned
        }
        builtInTranscriptGenerationCheckedAt = Date()
        builtInTranscriptGenerationOffered = offered && inPlan
        builtInTranscriptGenerationNotInPlan = offered && !inPlan
    }

    var builtInTranscriptGenerationState: TranscriptGenerationCloudState {
        guard settingsStore.primuseAIEnabled, settingsStore.hasBuiltInAIConsent else { return .builtInAIOff }
        guard PrimuseAIRelayClient.isSupportedOnCurrentDevice else { return .deviceUnsupported }
        guard AIAvailabilityPolicy.decision(
            for: .bundledRemote,
            regionContext: regionAvailability.context
        ).isAllowed else { return .regionRestricted }
        if builtInTranscriptGenerationNotInPlan { return .notInPlan }
        return builtInTranscriptGenerationOffered ? .ready : .notOffered
    }

    /// 自己的 Google 密钥:用「听歌识词」里设好的密钥与转写模型,不看听歌识词开没开。
    var ownKeyTranscriptGenerationState: TranscriptGenerationCloudState {
        let configuration = lyricsTranscriptionSettingsStore.configuration
        guard AIAudioTranscriptionPolicy.supports(configuration: configuration),
              lyricsTranscriptionCredentialAvailable else { return .ownKeyNotConfigured }
        guard AIProviderRegionPolicy.allows(
            configuration: configuration,
            region: regionAvailability.context.region,
            purpose: .generation
        ), regionAvailability.remoteProviderDecision.isAllowed else { return .regionRestricted }
        return .ready
    }

    /// 今天和这个周期还能生成几段;读不到返回 nil。
    func transcriptGenerationAllowance() async -> SpokenTranscriptBuiltInAllowance? {
        guard builtInTranscriptGenerationState == .ready else { return nil }
        return await primuseRelayClient.transcriptGenerationAllowance()
    }

    /// 内置 AI 识别一段(最长 10 分钟的 M4A);中转按段计次。
    func transcribeTranscriptSegmentWithBuiltIn(fileURL: URL) async -> AIAudioTranscriptionOutcome {
        let regionSnapshot = regionAvailability.snapshot
        guard builtInTranscriptGenerationState == .ready else { return .unavailable }
        do {
            let result = try await primuseRelayClient.transcribeTranscriptSegment(fileURL: fileURL)
            guard regionSnapshot == regionAvailability.snapshot else { return .failed }
            return .success(AIAudioTranscriptionExecution(
                result: result,
                providerName: String(localized: "ai_primuse_relay_name"),
                fallbackDepth: 0
            ))
        } catch is CancellationError {
            return .failed
        } catch let error as PrimuseAIRelayError {
            guard case .requestFailed(let statusCode, let code, _) = error else { return .failed }
            plog("[transcript] built-in AI refused: \(statusCode) \(code)")
            switch code {
            case "feature_quota_exhausted", "daily_request_limit_exhausted", "daily_quota_exhausted":
                return .limitReached
            case "period_quota_exhausted":
                return .monthlyLimitReached
            case "audio_too_long", "request_too_large":
                return .tooLong
            case "feature_not_in_plan":
                builtInTranscriptGenerationOffered = false
                builtInTranscriptGenerationNotInPlan = true
                builtInTranscriptGenerationCheckedAt = Date()
                return .notInPlan
            case "feature_disabled", "feature_unavailable", "route_not_found":
                builtInTranscriptGenerationOffered = false
                builtInTranscriptGenerationCheckedAt = Date()
                return .unavailable
            default:
                return .failed
            }
        } catch {
            return .failed
        }
    }

    /// 自己的 Google 密钥识别一段。上传前已在文稿生成里请用户确认过。
    func transcribeTranscriptSegmentWithOwnKey(
        fileURL: URL,
        mimeType: String,
        displayName: String
    ) async -> AIAudioTranscriptionOutcome {
        guard ownKeyTranscriptGenerationState == .ready else { return .unavailable }
        let regionSnapshot = regionAvailability.snapshot
        let configuration = await resolvedLyricsTranscriptionConfiguration()
        guard AIAudioTranscriptionPolicy.supports(configuration: configuration),
              AIAudioTranscriptionPolicy.supportsInput(mimeType: mimeType),
              AIRegionRequestPolicy.canSendRemoteRequest(
                captured: regionSnapshot,
                latest: regionAvailability.snapshot,
                configuration: configuration
              ) else { return .unavailable }
        let request = AIAudioTranscriptionRequest(
            audioFileURL: fileURL,
            mimeType: mimeType,
            displayName: displayName
        )
        do {
            let result = try await engine.transcribeAudio(
                request,
                configuration: configuration,
                regionContext: regionSnapshot.context,
                hasExplicitAudioUploadConsent: true,
                requestAuthorization: regionAuthorization(
                    for: regionSnapshot,
                    configuration: configuration
                )
            )
            guard AIRegionRequestPolicy.canCommitRemoteResponse(
                captured: regionSnapshot,
                latest: regionAvailability.snapshot,
                configuration: configuration
            ) else { return .failed }
            return .success(AIAudioTranscriptionExecution(
                result: result,
                providerName: configuration.displayName,
                fallbackDepth: 0
            ))
        } catch is CancellationError {
            return .failed
        } catch {
            plog("[transcript] own key failed: \(error)")
            return .failed
        }
    }

    func prepareLyricsTranscriptionCredentialMigration() async {
        _ = await hasStoredLyricsTranscriptionAPIKey()
    }

    func hasStoredLyricsTranscriptionAPIKey() async -> Bool {
        let configuration = await resolvedLyricsTranscriptionConfiguration()
        let isAvailable: Bool
        if case .ready = await credentialStore.lookupAPIKey(configuration: configuration) {
            isAvailable = true
        } else {
            isAvailable = false
        }
        lyricsTranscriptionCredentialAvailable = isAvailable
        return isAvailable
    }

    func saveLyricsTranscriptionSettings(
        configuration: AIRemoteProviderConfiguration,
        isEnabled: Bool,
        hasExplicitAudioUploadConsent: Bool,
        usesBuiltIn: Bool,
        apiKey: String?
    ) async throws {
        let normalized = LyricsTranscriptionSettingsStore
            .normalizedGoogleConfiguration(configuration)
        let decision = AIAvailabilityPolicy.decision(
            for: usesBuiltIn ? .bundledRemote : .userConfiguredRemote,
            regionContext: regionAvailability.context
        )
        guard decision.isAllowed else {
            throw MusicIntelligenceError.unavailable(.regionRestricted)
        }
        guard AIAudioTranscriptionPolicy.isCompatibleEndpoint(
            configuration: normalized
        ) else {
            throw AIRemoteEndpointValidationError.unsupportedCapability
        }

        _ = await resolvedLyricsTranscriptionConfiguration()
        var hasDedicatedCredential = false
        if configuration.backend.requiresAPIKey, let apiKey,
           !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await credentialStore.saveAPIKey(apiKey, configuration: normalized)
            hasDedicatedCredential = true
        } else if case .ready = await credentialStore.lookupAPIKey(
            configuration: normalized
        ) {
            hasDedicatedCredential = true
        }

        try lyricsTranscriptionSettingsStore.save(
            configuration: normalized,
            isEnabled: isEnabled,
            hasExplicitAudioUploadConsent: hasExplicitAudioUploadConsent,
            usesBuiltIn: usesBuiltIn,
            credentialMigrationCompleted: hasDedicatedCredential
                || lyricsTranscriptionSettingsStore.legacyCredentialConfiguration == nil
        )
        _ = await hasStoredLyricsTranscriptionAPIKey()
        if usesBuiltIn { await refreshBuiltInTranscriptionOffer(force: true) }
    }

    func deleteLyricsTranscriptionAPIKey() async throws {
        try await credentialStore.deleteAPIKey(
            configuration: lyricsTranscriptionSettingsStore.configuration
        )
        lyricsTranscriptionSettingsStore.markCredentialMigrationCompleted()
        lyricsTranscriptionCredentialAvailable = false
    }

    private func resolvedLyricsTranscriptionConfiguration() async
        -> AIRemoteProviderConfiguration {
        _ = lyricsTranscriptionSettingsStore.adoptLegacySettingsIfNeeded(
            from: settingsStore
        )
        let dedicated = lyricsTranscriptionSettingsStore.configuration
        guard !lyricsTranscriptionSettingsStore.credentialMigrationCompleted,
              let legacy = lyricsTranscriptionSettingsStore
                .legacyCredentialConfiguration else {
            return dedicated
        }

        switch await credentialStore.lookupAPIKey(configuration: dedicated) {
        case .ready:
            lyricsTranscriptionSettingsStore.markCredentialMigrationCompleted()
            return dedicated
        case .notConfigured:
            switch await credentialStore.lookupAPIKey(configuration: legacy) {
            case .ready(let apiKey):
                do {
                    _ = try await credentialStore.saveAPIKey(
                        apiKey,
                        configuration: dedicated
                    )
                    lyricsTranscriptionSettingsStore.markCredentialMigrationCompleted()
                    return dedicated
                } catch {
                    return Self.configuration(
                        dedicated,
                        usingCredentialScopeFrom: legacy
                    )
                }
            case .notConfigured:
                lyricsTranscriptionSettingsStore.markCredentialMigrationCompleted()
                return dedicated
            case .temporarilyUnavailable, .failed:
                return Self.configuration(
                    dedicated,
                    usingCredentialScopeFrom: legacy
                )
            }
        case .temporarilyUnavailable, .failed:
            return dedicated
        }
    }

    private static func configuration(
        _ configuration: AIRemoteProviderConfiguration,
        usingCredentialScopeFrom legacy: AIRemoteProviderConfiguration
    ) -> AIRemoteProviderConfiguration {
        var resolved = configuration
        resolved.id = legacy.id
        resolved.baseURL = legacy.baseURL
        resolved.apiStyle = legacy.apiStyle
        resolved.apiPathMode = legacy.apiPathMode
        resolved.authenticationStyle = legacy.authenticationStyle
        resolved.allowInsecureLocalHTTP = legacy.allowInsecureLocalHTTP
        return resolved
    }

    func hasStoredAPIKey(configuration: AIRemoteProviderConfiguration) async -> Bool {
        guard configuration.backend.requiresAPIKey else { return false }
        switch await credentialStore.lookupAPIKey(configuration: configuration) {
        case .ready: return true
        #if os(macOS)
        case .temporarilyUnavailable(errSecInteractionNotAllowed): return true
        #endif
        default: return false
        }
    }

    func save(
        configuration: AIRemoteProviderConfiguration,
        hasExplicitRemoteConsent: Bool,
        apiKey: String?
    ) async throws {
        let decision = AIAvailabilityPolicy.decision(
            for: .userConfiguredRemote,
            regionContext: regionAvailability.context
        )
        guard decision.isAllowed else {
            throw MusicIntelligenceError.unavailable(.regionRestricted)
        }
        await prepareLyricsTranscriptionCredentialMigration()
        try configuration.validateGenerationConfiguration()
        if configuration.backend.requiresAPIKey, let apiKey,
           !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await credentialStore.saveAPIKey(apiKey, configuration: configuration)
        }
        try settingsStore.save(
            configuration: configuration,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent
        )
        semanticPlanCache.removeAll(keepingCapacity: true)
        recommendationCache.removeAll(keepingCapacity: true)
        primuseRelaySemanticPlanCache.removeAll(keepingCapacity: true)
        primuseRelayRecommendationCache.removeAll(keepingCapacity: true)
    }

    func save(
        providerSet: AIRemoteProviderSet,
        primuseRelayEnabled: Bool,
        servicePreferences: AIServicePreferences? = nil,
        semanticSearchEnabled: Bool,
        recommendationsEnabled: Bool,
        hasExplicitRemoteConsent: Bool,
        hasExplicitListeningContextConsent: Bool,
        apiKeys: [UUID: String]
    ) async throws {
        let decision = AIAvailabilityPolicy.decision(
            for: .userConfiguredRemote,
            regionContext: regionAvailability.context
        )
        guard decision.isAllowed else {
            throw MusicIntelligenceError.unavailable(.regionRestricted)
        }
        await prepareLyricsTranscriptionCredentialMigration()
        let normalized = providerSet.normalized()
        for provider in normalized.providers where provider.isEnabled {
            try provider.validateGenerationConfiguration()
        }
        for provider in normalized.providers where provider.backend.requiresAPIKey {
            guard let apiKey = apiKeys[provider.id],
                  !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            _ = try await credentialStore.saveAPIKey(apiKey, configuration: provider)
        }
        let preservesLegacyAudioSettings = settingsStore.audioTranscriptionEnabled
            && normalized.routedProviders.contains {
                AIAudioTranscriptionPolicy.supports(configuration: $0)
            }
        try settingsStore.save(
            providerSet: normalized,
            primuseRelayEnabled: primuseRelayEnabled,
            servicePreferences: servicePreferences,
            semanticSearchEnabled: semanticSearchEnabled,
            recommendationsEnabled: recommendationsEnabled,
            audioTranscriptionEnabled: preservesLegacyAudioSettings,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent,
            hasExplicitListeningContextConsent: hasExplicitListeningContextConsent,
            hasExplicitAudioUploadConsent: preservesLegacyAudioSettings
                && settingsStore.hasExplicitAudioUploadConsent
        )
        semanticPlanCache.removeAll(keepingCapacity: true)
        recommendationCache.removeAll(keepingCapacity: true)
        primuseRelaySemanticPlanCache.removeAll(keepingCapacity: true)
        primuseRelayRecommendationCache.removeAll(keepingCapacity: true)
    }

    func deleteAPIKey(configuration: AIRemoteProviderConfiguration) async throws {
        guard configuration.backend.requiresAPIKey else { return }
        _ = lyricsTranscriptionSettingsStore.adoptLegacySettingsIfNeeded(
            from: settingsStore
        )
        if !lyricsTranscriptionSettingsStore.credentialMigrationCompleted,
           lyricsTranscriptionSettingsStore.legacyCredentialConfiguration?.id
                == configuration.id {
            await prepareLyricsTranscriptionCredentialMigration()
            guard lyricsTranscriptionSettingsStore.credentialMigrationCompleted else {
                throw AICredentialStoreError.persistenceFailed
            }
        }
        try await credentialStore.deleteAPIKey(configuration: configuration)
        semanticPlanCache.removeAll(keepingCapacity: true)
        recommendationCache.removeAll(keepingCapacity: true)
        primuseRelaySemanticPlanCache.removeAll(keepingCapacity: true)
        primuseRelayRecommendationCache.removeAll(keepingCapacity: true)
    }

    func availableModels(
        configuration: AIRemoteProviderConfiguration,
        apiKey: String?
    ) async throws -> [AIProviderModel] {
        let regionSnapshot = regionAvailability.snapshot
        let decision = AIAvailabilityPolicy.decision(
            for: .userConfiguredRemote,
            regionContext: regionSnapshot.context
        )
        guard decision.isAllowed else {
            throw MusicIntelligenceError.unavailable(.regionRestricted)
        }
        try configuration.validateGenerationConfiguration()
        let models = try await engine.listModels(
            configuration: configuration,
            apiKeyOverride: apiKey,
            requestAuthorization: regionAuthorization(
                for: regionSnapshot,
                configuration: configuration,
                purpose: .modelCatalog
            )
        )
        guard AIRegionRequestPolicy.canCommitRemoteResponse(
            captured: regionSnapshot,
            latest: regionAvailability.snapshot,
            configuration: configuration,
            purpose: .modelCatalog
        ) else {
            throw MusicIntelligenceError.unavailable(.temporarilyUnavailable)
        }
        return AIProviderRegionPolicy.filterModels(
            models,
            configuration: configuration,
            region: regionSnapshot.context.region
        )
    }

    func testConnection(
        configuration: AIRemoteProviderConfiguration,
        apiKey: String?
    ) async throws {
        let regionSnapshot = regionAvailability.snapshot
        let region = regionSnapshot.context
        let decision = AIAvailabilityPolicy.decision(
            for: .userConfiguredRemote,
            regionContext: region
        )
        guard decision.isAllowed else {
            throw MusicIntelligenceError.unavailable(.regionRestricted)
        }
        var enabledConfiguration = configuration
        enabledConfiguration.isEnabled = true
        try enabledConfiguration.validateGenerationConfiguration()
        // Connection diagnostics send only this built-in phrase. They never
        // include a search term, lyrics, library metadata, or listening
        // history, so they are independent from content-sharing consent.
        _ = try await engine.interpretSearch(
            AISemanticSearchRequest(
                query: "quiet evening music",
                languageCode: "en",
                maximumExpansionTerms: 2
            ),
            configuration: enabledConfiguration,
            regionContext: region,
            hasExplicitRemoteConsent: true,
            apiKeyOverride: apiKey,
            requestAuthorization: regionAuthorization(
                for: regionSnapshot,
                configuration: enabledConfiguration
            )
        )
        guard AIRegionRequestPolicy.canCommitRemoteResponse(
            captured: regionSnapshot,
            latest: regionAvailability.snapshot,
            configuration: enabledConfiguration
        ) else {
            throw MusicIntelligenceError.unavailable(.temporarilyUnavailable)
        }
    }

    func testPrimuseRelayConnection(
        providerSet: AIRemoteProviderSet,
        apiKeyOverrides: [UUID: String]
    ) async -> PrimuseAIRelayConnectionReport {
        // 测试连接也会注册这台设备,设置页在同意之前会先弹同意页;这里再挡一道。
        guard settingsStore.primuseAIEnabled, settingsStore.hasBuiltInAIConsent else {
            return PrimuseAIRelayConnectionReport(
                outcome: .unavailable(PrimuseAIRelayDiagnostic(
                    category: .serviceAuthentication,
                    code: "consent_required"
                )),
                fallback: .none
            )
        }
        let regionSnapshot = regionAvailability.snapshot
        let decision = AIAvailabilityPolicy.decision(
            for: .bundledRemote,
            regionContext: regionSnapshot.context
        )
        guard decision.isAllowed else {
            let code = decision.denialReason == .regionRestricted
                ? "region_restricted"
                : "region_undetermined"
            return PrimuseAIRelayConnectionReport(
                outcome: .unavailable(PrimuseAIRelayDiagnostic(
                    category: .regionRestriction,
                    code: code
                )),
                fallback: await verifiedPrimuseRelayFallback(
                    providerSet: providerSet,
                    apiKeyOverrides: apiKeyOverrides
                )
            )
        }

        do {
            let authenticationMethod = try await primuseRelayClient.testConnection()
            guard regionSnapshot == regionAvailability.snapshot,
                  AIAvailabilityPolicy.decision(
                    for: .bundledRemote,
                    regionContext: regionAvailability.context
                  ).isAllowed else {
                return PrimuseAIRelayConnectionReport(
                    outcome: .unavailable(PrimuseAIRelayDiagnostic(
                        category: .regionRestriction,
                        code: "region_changed"
                    )),
                    fallback: await verifiedPrimuseRelayFallback(
                        providerSet: providerSet,
                        apiKeyOverrides: apiKeyOverrides
                    )
                )
            }
            return PrimuseAIRelayConnectionReport(
                outcome: .available(authenticationMethod),
                fallback: .none
            )
        } catch {
            var diagnostic = PrimuseAIRelayDiagnostic.classify(error)
            if diagnostic.category == .deviceRegistration {
                diagnostic.fallbackCode = await primuseRelayClient.lastEnrollmentFallbackCode
            }
            return PrimuseAIRelayConnectionReport(
                outcome: .unavailable(diagnostic),
                fallback: await verifiedPrimuseRelayFallback(
                    providerSet: providerSet,
                    apiKeyOverrides: apiKeyOverrides
                )
            )
        }
    }

    private func verifiedPrimuseRelayFallback(
        providerSet: AIRemoteProviderSet,
        apiKeyOverrides: [UUID: String]
    ) async -> PrimuseAIRelayConnectionReport.Fallback {
        guard providerSet.fallbackEnabled, settingsStore.primuseAIEnabled,
              settingsStore.hasBuiltInAIConsent else { return .none }
        let decision = AIAvailabilityPolicy.decision(
            for: .userConfiguredRemote,
            regionContext: regionAvailability.context
        )
        guard decision.isAllowed else { return .localOnly }

        var candidates: [(index: Int, provider: AIRemoteProviderConfiguration, apiKey: String?)] = []
        for (index, configuredProvider) in providerSet.routedProviders.enumerated() {
            guard !configuredProvider.backend.requiresRemoteConsent || settingsStore.hasExplicitRemoteConsent else { continue }
            var provider = configuredProvider
            guard !provider.generationModel
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  AIProviderRegionPolicy.allows(
                    configuration: provider,
                    region: regionAvailability.context.region,
                    purpose: .generation
                  ) else { continue }
            provider.requestTimeout = min(
                max(provider.requestTimeout, AIRequestTimeoutPolicy.minimum),
                6
            )
            let draftKey = apiKeyOverrides[provider.id]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            candidates.append((
                index: index,
                provider: provider,
                apiKey: draftKey?.isEmpty == false ? draftKey : nil
            ))
        }
        guard !candidates.isEmpty else { return .localOnly }

        return await withTaskGroup(
            of: (Int, String?).self,
            returning: PrimuseAIRelayConnectionReport.Fallback.self
        ) { group in
            for candidate in candidates {
                group.addTask { [weak self] in
                    guard let self else { return (candidate.index, nil) }
                    do {
                        try await self.testConnection(
                            configuration: candidate.provider,
                            apiKey: candidate.apiKey
                        )
                        let name = candidate.provider.displayName
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        return (
                            candidate.index,
                            name.isEmpty
                                ? String(localized: "ai_provider_default_name")
                                : name
                        )
                    } catch {
                        return (candidate.index, nil)
                    }
                }
            }
            var verified: [(index: Int, name: String)] = []
            for await (index, name) in group {
                if let name { verified.append((index, name)) }
            }
            guard let best = verified.min(by: { $0.index < $1.index }) else {
                return .localOnly
            }
            return .remoteProvider(best.name)
        }
    }

    private func regionAuthorization(
        for captured: AIRegionSnapshot,
        configuration: AIRemoteProviderConfiguration,
        purpose: AIProviderRegionPurpose = .generation
    ) -> @Sendable () async -> Bool {
        let availability = regionAvailability
        return {
            await MainActor.run {
                AIRegionRequestPolicy.canSendRemoteRequest(
                    captured: captured,
                    latest: availability.snapshot,
                    configuration: configuration,
                    purpose: purpose
                )
            }
        }
    }
}

/// 各处智能推荐上一次的结果。存在本机(不同步),重开 App 也接着沿用到刷新间隔结束。
@MainActor
final class AIRecommendationReuseStore {
    static let storageKey = "primuse.ai.recommendationReuse.v1"

    let defaults: UserDefaults
    private var entries: [String: AIRecommendationReuseEntry]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.storageKey).flatMap {
            try? JSONDecoder().decode([String: AIRecommendationReuseEntry].self, from: $0)
        } ?? [:]
    }

    func entry(for slot: String) -> AIRecommendationReuseEntry? {
        entries[slot]
    }

    func store(_ entry: AIRecommendationReuseEntry, for slot: String) {
        entries = AIRecommendationReusePolicy.storing(entry, for: slot, in: entries)
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

enum AIRecommendationFeedback: Equatable {
    case idle
    case loading
    case needsConsent
    case success(
        summary: String,
        providerName: String,
        fallbackDepth: Int,
        scene: AIRecommendationScene,
        isCached: Bool
    )
    case localFallback(
        providerName: String?,
        fallbackDepth: Int,
        reason: AIRecommendationFallbackReason
    )
}

enum AIRecommendationContextBuilder {

    /// 推荐语跟界面语言走，并且带上字形：只给 `zh` 时模型会跟着候选歌曲的
    /// 语言写，粤语歌一多整段推荐语就变成繁体（#161）。提示词里写明语言名见
    /// `AIOutputLanguage`；别的文字系统写回来的推荐语不显示。
    static var recommendationLanguageCode: String { AIOutputLanguage.current }

    @MainActor
    static func request(
        scene: AIRecommendationScene,
        intent: String? = nil,
        candidates: [Song],
        maximumResults: Int = 12,
        minimumResults: Int = 10,
        candidateLimit: Int = 36,
        unit: AIRecommendationUnit = .songs,
        albumCandidates: [AIRecommendationAlbumCandidate] = [],
        followsTimeOfDay: Bool = true,
        history: PlayHistoryStore = .shared,
        topSongs: [PlayHistoryStore.RankedItem]? = nil,
        now: Date = Date()
    ) -> AIRecommendationRequest? {
        let albums = unit.includesAlbums ? albumCandidates : []
        // 调用方在主线程外排好的一年榜(`topSongsOffTheMain`);没给时照旧当场排。
        let topSongs = topSongs ?? history.topSongs(in: .year, limit: 36)
        let limit = min(max(0, candidateLimit), AIRecommendationRequest.maximumCandidates)
        var wanted = Set(topSongs.map(\.id))
        var metadataByID: [String: Song] = [:]
        var selected: [Song] = []
        var selectedIDs = Set<String>()
        var hasCandidate = false
        for song in candidates where !song.id.isEmpty {
            hasCandidate = true
            if selected.count < limit, selectedIDs.insert(song.id).inserted { selected.append(song) }
            if wanted.remove(song.id) != nil { metadataByID[song.id] = song }
            if selected.count == limit, wanted.isEmpty { break }
        }
        guard hasCandidate || !albums.isEmpty else { return nil }
        var preferenceArtistCounts: [String: Int] = [:]
        let preferences = Array(topSongs.compactMap { item -> AIRecommendationPreference? in
            let artist = metadataByID[item.id]?.artistName ?? item.subtitle
            let normalizedArtist = artist
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let artistKey = normalizedArtist.isEmpty ? "song:\(item.id)" : normalizedArtist
            guard preferenceArtistCounts[artistKey, default: 0] < 2 else { return nil }
            preferenceArtistCounts[artistKey, default: 0] += 1
            return AIRecommendationPreference(
                title: item.title,
                artist: artist,
                genre: metadataByID[item.id]?.genre,
                playCount: item.playCount
            )
        }.prefix(12))
        let recommendationCandidates = selected.map { song in
            let durationSeconds = song.duration.isFinite ? Int(max(0, min(song.duration, 86_400)).rounded()) : 0
            return AIRecommendationCandidate(
                songID: song.id,
                title: song.title,
                artist: song.artistName ?? "",
                genre: song.genre,
                year: song.year,
                durationSeconds: durationSeconds
            )
        }
        return AIRecommendationRequest(
            // AI 歌单以提示词为准:不按钟点把「自动」换成睡前、通勤,
            // 否则深夜要一份跑步歌单,服务收到的场景却是「睡前」。
            scene: followsTimeOfDay ? AIRecommendationSceneResolver.resolved(scene, at: now) : scene,
            intent: intent,
            languageCode: Self.recommendationLanguageCode,
            preferences: preferences,
            candidates: recommendationCandidates,
            maximumResults: maximumResults,
            minimumResults: minimumResults,
            unit: unit,
            albumCandidates: albums
        )
    }
}

@MainActor
enum AIPlaylistGeneration {
    enum Batch {
        case added([String])
        case empty
        case retry(after: TimeInterval)
        case stopped
    }

    static func fill(
        to requestedCount: Int,
        startingWith selectedIDs: [String],
        candidates: (Set<String>) async -> [Song],
        request: ([Song], Int, Bool) async -> Batch,
        wait: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) async -> Int {
        let target = min(requestedCount, AISmartPlaylistConfiguration.maximumSelectionCount)
        var selected = Set(selectedIDs)
        var emptyPage = Set<String>()
        while selected.count < target, !Task.isCancelled {
            let excluded = selected.union(emptyPage)
            let available = await candidates(excluded)
            var seen = excluded
            var page: [Song] = []
            for song in available where song.isPlayable && !song.id.isEmpty && seen.insert(song.id).inserted {
                page.append(song)
                if page.count == AIRecommendationRequest.maximumCandidates { break }
            }
            guard !page.isEmpty, !Task.isCancelled else { break }
            let count = min(target - selected.count, page.count, AIRecommendationRequest.maximumSongSelections)
            var batch = await request(page, count, !selected.isEmpty)
            if case .retry(let seconds) = batch, seconds.isFinite, seconds <= 120, !Task.isCancelled {
                do { try await wait(max(1, seconds.rounded(.up))) } catch { break }
                guard !Task.isCancelled else { break }
                batch = await request(page, count, !selected.isEmpty)
            }
            switch batch {
            case .added(let ids):
                let previousCount = selected.count
                selected.formUnion(ids)
                guard selected.count > previousCount else { return selected.count }
                emptyPage.removeAll()
            case .empty:
                // Try one different page when the service finds no match.
                guard emptyPage.isEmpty else { return selected.count }
                emptyPage = Set(page.map(\.id))
            case .retry, .stopped:
                return selected.count
            }
        }
        return selected.count
    }
}

@MainActor
@Observable
final class AIRecommendationViewModel {
    private(set) var feedback: AIRecommendationFeedback = .idle
    // crash-pattern: allow song-id-collection-property AI playlist recommendation picks bounded by requested playlist size (<= 100 songs)
    private(set) var orderedSongIDs: [String] = []
    private(set) var reasonsBySongID: [String: String] = [:]
    private(set) var orderedAlbumKeys: [String] = []
    private(set) var reasonsByAlbumKey: [String: String] = [:]
    private(set) var isStreaming = false
    private(set) var isPartial = false
    private(set) var retryAvailableAt: Date?
    private(set) var streamedSongCount = 0
    /// 上一次失败的细节(超时、被拒、网络不通),AI 歌单据此说清原因。
    private(set) var failureDetail: AIRecommendationFailureDetail?
    private var generation: UInt64 = 0

    func refreshPlaylist(
        intent: String,
        using intelligence: MusicIntelligenceService,
        songCount: Int,
        candidates: (Set<String>) async -> [Song]
    ) async -> Bool {
        let generatedCount = await AIPlaylistGeneration.fill(
            to: songCount, startingWith: orderedSongIDs, candidates: candidates,
            request: { page, batchCount, appending in
                let previousCount = self.orderedSongIDs.count
                let didGenerate = await self.refresh(
                    scene: .automatic,
                    intent: intent,
                    candidates: page,
                    using: intelligence,
                    forceRefresh: true,
                    maximumResults: batchCount,
                    minimumResults: min(8, batchCount),
                    candidateLimit: AIRecommendationRequest.maximumCandidates,
                    appending: appending,
                    followsTimeOfDay: false,
                    keepsStreamedSongsOnCancel: true
                )
                if didGenerate { return .added(Array(self.orderedSongIDs.dropFirst(previousCount))) }
                guard case .localFallback(_, _, let reason) = self.feedback else { return .stopped }
                switch reason {
                case .empty: return .empty
                case .minuteLimit, .busy:
                    return .retry(after: self.retryAvailableAt?.timeIntervalSinceNow ?? (reason == .busy ? 2 : 60))
                default:
                    if reason == .upstream, self.failureDetail?.httpStatus == 429 { return .retry(after: 60) }
                    return .stopped
                }
            }
        )
        isPartial = generatedCount < songCount
        return generatedCount > 0
    }

    @discardableResult
    func refresh(
        scene: AIRecommendationScene,
        intent: String? = nil,
        candidates: [Song],
        using intelligence: MusicIntelligenceService,
        forceRefresh: Bool = false,
        maximumResults: Int = 12,
        minimumResults: Int = 10,
        candidateLimit: Int = 36,
        appending: Bool = false,
        unit: AIRecommendationUnit = .songs,
        albumCandidates: [AIRecommendationAlbumCandidate] = [],
        reuseSurface: AIRecommendationSurface? = nil,
        refreshInterval: AIRecommendationRefreshInterval? = nil,
        followsTimeOfDay: Bool = true,
        keepsStreamedSongsOnCancel: Bool = false
    ) async -> Bool {
        finishRetryCooldown()
        generation &+= 1
        let operationGeneration = generation
        let previousFeedback = feedback
        let previousPartial = isPartial
        guard intelligence.settingsStore.recommendationsEnabled else {
            isStreaming = false
            if !appending {
                feedback = .idle
                orderedSongIDs = []
                reasonsBySongID = [:]
                clearAlbums()
            }
            return false
        }
        guard intelligence.canUseRecommendationContext else {
            isStreaming = false
            if !appending {
                feedback = .needsConsent
                orderedSongIDs = []
                reasonsBySongID = [:]
                clearAlbums()
            }
            return false
        }
        // 一年的收听榜在主线程外排好再问(几千条记录逐条判定、合并同一首歌);排的途中被新的一次取代或取消就到此为止。
        let topSongs = await PlayHistoryStore.shared.topSongsOffTheMain(in: .year, limit: 36)
        guard operationGeneration == generation, !Task.isCancelled else { if operationGeneration == generation { isStreaming = false }; return false }
        guard let request = AIRecommendationContextBuilder.request(
            scene: scene,
            intent: intent,
            candidates: candidates,
            maximumResults: maximumResults,
            minimumResults: minimumResults,
            candidateLimit: candidateLimit,
            unit: unit,
            albumCandidates: albumCandidates,
            followsTimeOfDay: followsTimeOfDay,
            topSongs: topSongs
        ) else {
            isStreaming = false
            if !appending {
                feedback = .idle
                orderedSongIDs = []
                reasonsBySongID = [:]
                clearAlbums()
            }
            return false
        }

        // 翻页追加问的是剩下的候选,不能顶替这一处的整份结果。
        let reuseSlot = appending ? nil : reuseSurface.map {
            AIRecommendationReusePolicy.slotKey(surface: $0, sceneSelection: scene, request: request)
        }
        let startingSongIDs = orderedSongIDs
        let startingIDs = Set(startingSongIDs)
        let startingReasons = reasonsBySongID
        let startingAlbumKeys = orderedAlbumKeys
        let startingAlbumReasons = reasonsByAlbumKey
        let outcome: AIRecommendationOutcome
        if !forceRefresh,
           let cached = intelligence.cachedRecommendationOutcome(
               for: request,
               reuseSlot: reuseSlot,
               refreshInterval: refreshInterval
           ) {
            isStreaming = false
            outcome = cached
        } else {
            if let retryAvailableAt, retryAvailableAt > Date() { return false }
            feedback = .loading
            failureDetail = nil
            isPartial = false
            streamedSongCount = 0
            isStreaming = true
            var hasReceivedStreamingSelection = false
            outcome = await intelligence.recommendationOutcome(
                for: request,
                forceRefresh: forceRefresh,
                reuseSlot: reuseSlot,
                refreshInterval: refreshInterval,
                onStreamEvent: { [weak self] event in
                    guard let self,
                          operationGeneration == self.generation,
                          !Task.isCancelled else { return }
                    switch event {
                    case .reset:
                        if appending {
                            self.orderedSongIDs.removeAll { !startingIDs.contains($0) }
                            self.reasonsBySongID = self.reasonsBySongID.filter {
                                startingIDs.contains($0.key)
                            }
                        } else {
                            self.orderedSongIDs = startingSongIDs
                            self.reasonsBySongID = startingReasons
                        }
                        self.orderedAlbumKeys = startingAlbumKeys
                        self.reasonsByAlbumKey = startingAlbumReasons
                        hasReceivedStreamingSelection = false
                    case .selection(let selection):
                        if !appending, !hasReceivedStreamingSelection {
                            self.orderedSongIDs = []
                            self.reasonsBySongID = [:]
                            self.clearAlbums()
                        }
                        hasReceivedStreamingSelection = true
                        if selection.kind == .album {
                            guard let albumKey = selection.albumKey,
                                  !self.orderedAlbumKeys.contains(albumKey) else { return }
                            self.orderedAlbumKeys.append(albumKey)
                            self.reasonsByAlbumKey[albumKey] = AIOutputLanguage.filtered(selection.reason, languageCode: request.languageCode)
                            return
                        }
                        guard !self.orderedSongIDs.contains(selection.songID) else { return }
                        self.orderedSongIDs.append(selection.songID)
                        self.reasonsBySongID[selection.songID] = AIOutputLanguage.filtered(selection.reason, languageCode: request.languageCode)
                        self.streamedSongCount += 1
                    case .completed:
                        break
                    }
                }
            )
        }
        guard operationGeneration == generation, !Task.isCancelled else {
            if operationGeneration == generation {
                isStreaming = false
                let streamed = keepsStreamedSongsOnCancel ? orderedSongIDs.compactMap { id -> AIRecommendationSelection? in
                    guard !startingIDs.contains(id), let reason = reasonsBySongID[id] else { return nil }
                    return AIRecommendationSelection(songID: id, reason: reason)
                } : []
                orderedSongIDs = startingSongIDs
                reasonsBySongID = startingReasons
                orderedAlbumKeys = startingAlbumKeys
                reasonsByAlbumKey = startingAlbumReasons
                feedback = previousFeedback
                isPartial = previousPartial
                if !streamed.isEmpty, intelligence.canUseRecommendationContext {
                    let kept = AIRecommendationPlan(selections: streamed).normalized(for: request).songSelections
                    for selection in kept {
                        orderedSongIDs.append(selection.songID)
                        reasonsBySongID[selection.songID] = selection.reason
                    }
                    if !kept.isEmpty { isPartial = true; return true }
                }
            }
            return false
        }
        isStreaming = false
        // 自动刷新没成功、手里还有上次的推荐时，状态照旧停在上次：用户照样有歌可看，
        // 「智能服务繁忙，已保留现有推荐」只会让人以为坏了。用户自己点的刷新照实说原因。
        let keepsPreviousStatus = !forceRefresh && !appending && !startingSongIDs.isEmpty
        switch outcome {
        case .unavailable:
            orderedSongIDs = startingSongIDs
            reasonsBySongID = startingReasons
            orderedAlbumKeys = startingAlbumKeys
            reasonsByAlbumKey = startingAlbumReasons
            feedback = keepsPreviousStatus ? previousFeedback : .localFallback(
                providerName: nil,
                fallbackDepth: 0,
                reason: .unavailable
            )
            return false
        case .success(let execution):
            isPartial = execution.plan.isPartial
            if appending {
                // Paging only ever adds songs; the albums stay as they were.
                orderedAlbumKeys = startingAlbumKeys
                reasonsByAlbumKey = startingAlbumReasons
                let additions = execution.plan.songSelections.filter {
                    !startingIDs.contains($0.songID)
                }
                guard !additions.isEmpty else {
                    orderedSongIDs = startingSongIDs
                    reasonsBySongID = startingReasons
                    feedback = previousFeedback
                    return false
                }
                orderedSongIDs = startingSongIDs + additions.map(\.songID)
                reasonsBySongID = startingReasons
                for selection in additions {
                    reasonsBySongID[selection.songID] = selection.reason
                }
            } else {
                let songs = execution.plan.songSelections
                orderedSongIDs = songs.map(\.songID)
                reasonsBySongID = Dictionary(
                    songs.map { ($0.songID, $0.reason) },
                    uniquingKeysWith: { first, _ in first }
                )
                let albums = execution.plan.albumSelections.compactMap { selection in
                    selection.albumKey.map { ($0, selection.reason) }
                }
                orderedAlbumKeys = albums.map { $0.0 }
                reasonsByAlbumKey = Dictionary(albums, uniquingKeysWith: { first, _ in first })
            }
            feedback = .success(
                summary: execution.plan.summary,
                providerName: execution.providerName,
                fallbackDepth: execution.fallbackDepth,
                scene: execution.resolvedScene,
                isCached: execution.isCached
            )
            return true
        case .empty(let providerName, let fallbackDepth):
            orderedSongIDs = startingSongIDs
            reasonsBySongID = startingReasons
            orderedAlbumKeys = startingAlbumKeys
            reasonsByAlbumKey = startingAlbumReasons
            feedback = keepsPreviousStatus ? previousFeedback : .localFallback(
                providerName: providerName,
                fallbackDepth: fallbackDepth,
                reason: .empty
            )
            return false
        case .failed(let reason, let retryAt, let detail):
            retryAvailableAt = retryAt
            failureDetail = detail
            orderedSongIDs = startingSongIDs
            reasonsBySongID = startingReasons
            orderedAlbumKeys = startingAlbumKeys
            reasonsByAlbumKey = startingAlbumReasons
            feedback = keepsPreviousStatus ? previousFeedback : .localFallback(
                providerName: nil,
                fallbackDepth: 0,
                reason: reason
            )
            return false
        }
    }

    #if DEBUG
    /// 截图钩子:不问服务,直接放进一份排好的结果。
    func debugApply(_ selections: [AIRecommendationSelection]) {
        generation &+= 1
        isStreaming = false
        isPartial = false
        let songs = selections.filter { $0.kind == .song }
        orderedSongIDs = songs.map(\.songID)
        reasonsBySongID = Dictionary(
            songs.map { ($0.songID, $0.reason) },
            uniquingKeysWith: { first, _ in first }
        )
        let albums = selections.compactMap { selection in
            selection.albumKey.map { ($0, selection.reason) }
        }
        orderedAlbumKeys = albums.map { $0.0 }
        reasonsByAlbumKey = Dictionary(albums, uniquingKeysWith: { first, _ in first })
        feedback = .success(
            summary: "",
            providerName: "Debug",
            fallbackDepth: 0,
            scene: .automatic,
            isCached: true
        )
    }
    #endif

    func orderedSongs(from candidates: [Song]) -> [Song] {
        guard !orderedSongIDs.isEmpty else {
            return isStreaming ? [] : candidates
        }
        let byID = Dictionary(
            candidates.map { ($0.id, $0) },
            uniquingKeysWith: { current, _ in current }
        )
        return orderedSongIDs.compactMap { byID[$0] }
    }

    /// 对不上界面语言、被滤成空串的推荐语当作没有。
    func reason(for songID: String) -> String? {
        reasonsBySongID[songID].flatMap { $0.isEmpty ? nil : $0 }
    }

    func albumReason(for albumKey: String) -> String? {
        reasonsByAlbumKey[albumKey].flatMap { $0.isEmpty ? nil : $0 }
    }

    private func clearAlbums() {
        orderedAlbumKeys = []
        reasonsByAlbumKey = [:]
    }

    func finishRetryCooldown() {
        if let retryAvailableAt, retryAvailableAt.timeIntervalSinceReferenceDate <= Date().timeIntervalSinceReferenceDate {
            self.retryAvailableAt = nil
        }
    }

    var statusText: String {
        if isPartial, !orderedSongIDs.isEmpty {
            return String(
                format: String(localized: "ai_recommendation_stream_partial_format"),
                orderedSongIDs.count
            )
        }
        switch feedback {
        case .idle:
            return String(localized: "ai_recommendation_status_local")
        case .loading:
            if streamedSongCount > 0 {
                return String(
                    format: String(localized: "ai_recommendation_stream_progress_format"),
                    streamedSongCount
                )
            }
            return String(localized: "ai_recommendation_status_loading")
        case .needsConsent:
            return String(localized: "ai_recommendation_status_needs_consent")
        case .success(_, let providerName, _, let scene, let isCached):
            if isCached {
                return String(
                    format: String(localized: "ai_recommendation_status_cached_format"),
                    providerName,
                    scene.localizedName
                )
            }
            // 主服务没回、由后备服务答的也照常写是谁按什么场景排的，不另说「主服务不可用」。
            return String(
                format: String(localized: "ai_recommendation_status_success_format"),
                providerName,
                scene.localizedName
            )
        case .localFallback(_, _, let reason):
            if !orderedSongIDs.isEmpty {
                return String(
                    format: String(localized: "ai_recommendation_stream_retained_format"),
                    orderedSongIDs.count
                )
            }
            let key: String
            switch reason {
            case .unavailable, .empty:
                if reason == .unavailable, let error = failureDetail?.appleAvailabilityError {
                    return error.localizedDescription
                }
                key = "ai_recommendation_status_failed_local"
            case .busy:
                key = "ai_recommendation_status_busy_local"
            case .minuteLimit:
                key = "ai_recommendation_status_minute_limit_local"
            case .dailyLimit:
                key = "ai_recommendation_status_daily_limit_local"
            case .monthlyLimit:
                key = "ai_recommendation_status_monthly_limit_local"
            case .regionRestricted:
                key = "ai_recommendation_status_region_restricted_local"
            case .deviceRegistration:
                key = "ai_recommendation_status_device_registration_local"
            case .authentication:
                key = "ai_recommendation_status_authentication_local"
            case .network:
                key = "ai_recommendation_status_network_local"
            case .upstream:
                key = "ai_recommendation_status_upstream_local"
            }
            return String(localized: String.LocalizationValue(key))
        }
    }

    /// 编辑器保留已生成的歌曲，并显示后续批次失败的原因。
    var playlistFailureText: String {
        guard case .localFallback(_, _, let reason) = feedback else {
            return statusText
        }
        return AIRecommendationFailureDetail.playlistMessage(reason: reason, detail: failureDetail)
    }

    var summaryText: String? {
        guard case .success(let summary, _, _, _, _) = feedback else { return nil }
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

extension AIRecommendationUnit {
    var localizedTitle: String {
        switch self {
        case .songs: String(localized: "ai_recommendation_unit_songs")
        case .albums: String(localized: "ai_recommendation_unit_albums")
        case .mixed: String(localized: "ai_recommendation_unit_mixed")
        }
    }

    /// 电视设置里按一下换到的下一档。
    var next: AIRecommendationUnit {
        switch self {
        case .mixed: .songs
        case .songs: .albums
        case .albums: .mixed
        }
    }
}

extension AIRecommendationRefreshInterval {
    static let pickerCases: [AIRecommendationRefreshInterval] = [
        .automatic, .realtime, .hourly, .sixHours, .daily,
    ]

    var localizedTitle: String {
        switch self {
        case .automatic: String(localized: "ai_recommendation_refresh_automatic")
        case .realtime: String(localized: "ai_recommendation_refresh_realtime")
        case .hourly: String(localized: "ai_recommendation_refresh_hourly")
        case .sixHours: String(localized: "ai_recommendation_refresh_six_hours")
        case .daily: String(localized: "ai_recommendation_refresh_daily")
        }
    }

    /// 选项上的名字;「自动」带上它此刻相当于哪一档。
    func displayTitle(automatic resolved: AIRecommendationRefreshInterval) -> String {
        guard self == .automatic else { return localizedTitle }
        return String(
            format: String(localized: "ai_recommendation_refresh_automatic_format"),
            resolved.localizedTitle
        )
    }

    /// 电视设置里按一下换到的下一档。
    var next: AIRecommendationRefreshInterval {
        let cases = Self.pickerCases
        let index = cases.firstIndex(of: self) ?? 0
        return cases[(index + 1) % cases.count]
    }
}

extension AIRecommendationScene {
    var localizedName: String {
        switch self {
        case .automatic: String(localized: "ai_recommendation_scene_automatic")
        case .driving: String(localized: "ai_recommendation_scene_driving")
        case .focus: String(localized: "ai_recommendation_scene_focus")
        case .workout: String(localized: "ai_recommendation_scene_workout")
        case .relaxation: String(localized: "ai_recommendation_scene_relaxation")
        case .bedtime: String(localized: "ai_recommendation_scene_bedtime")
        }
    }
}

private actor MusicIntelligenceEngine {
    private let credentialStore: any AICredentialStoring

    private let appleCloudAuthorization: @Sendable (UUID) async -> Bool

    init(credentialStore: any AICredentialStoring, appleCloudAuthorization: @escaping @Sendable (UUID) async -> Bool) {
        self.credentialStore = credentialStore
        self.appleCloudAuthorization = appleCloudAuthorization
    }

    func interpretSearch(
        _ request: AISemanticSearchRequest,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitRemoteConsent: Bool,
        apiKeyOverride: String? = nil,
        requestAuthorization: @escaping @Sendable () async -> Bool = { true }
    ) async throws -> AISemanticSearchPlan {
        let configuration = configuration.forGeneration()
        let candidates = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .semanticSearchInterpretation,
            regionContext: regionContext,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent
        )
        guard candidates.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }

        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            apiKeyOverride: apiKeyOverride,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }

        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.interpretSearch(request)
        }
    }

    func listModels(
        configuration: AIRemoteProviderConfiguration,
        apiKeyOverride: String?,
        requestAuthorization: @escaping @Sendable () async -> Bool
    ) async throws -> [AIProviderModel] {
        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            apiKeyOverride: apiKeyOverride,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.listModels()
        }
    }

    func translateLyrics(
        _ candidates: [LyricTranslationCandidate],
        targetLanguageCode: String,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitRemoteConsent: Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool,
        onTranslation: (@Sendable (_ id: String, _ text: String) -> Void)? = nil
    ) async throws -> [String: String] {
        let configuration = configuration.forGeneration()
        let routed = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .lyricsTranslation,
            regionContext: regionContext,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent
        )
        guard routed.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }

        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }
        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.translateLyrics(
                candidates,
                targetLanguageCode: targetLanguageCode,
                onTranslation: onTranslation
            )
        }
    }

    /// 罗马音和歌词翻译发的是同一种内容（歌词原文），走同一项能力与同意。
    func romanizeLyrics(
        _ lines: [LyricRomanizationAIExchange.Line],
        sourceLanguageCode: String,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitRemoteConsent: Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool
    ) async throws -> [String: String] {
        let configuration = configuration.forGeneration(atLeast: 30)
        let routed = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .lyricsTranslation,
            regionContext: regionContext,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent
        )
        guard routed.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }
        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }
        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.romanizeLyrics(lines, sourceLanguageCode: sourceLanguageCode)
        }
    }

    /// Tag cleanup is plain text generation over song titles and names —
    /// the same data and the same consent as lyric translation — so it is
    /// routed through that capability rather than a new one.
    func proposeTagCleanup(
        _ songs: [TagCleanupSong],
        languageCode: String,
        currentYear: Int,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitRemoteConsent: Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool
    ) async throws -> [TagCleanupProposal] {
        let configuration = configuration.forGeneration(atLeast: 45)
        let routed = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .lyricsTranslation,
            regionContext: regionContext,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent
        )
        guard routed.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }
        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }
        // A batch answer is long; give it more room than a single request.
        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.proposeTagCleanup(
                songs,
                languageCode: languageCode,
                currentYear: currentYear
            )
        }
    }

    /// New-song discovery is plain text generation over aggregated genre
    /// and artist names — library content under the same consent as tag
    /// cleanup — so it is routed through the same capability.
    func discoverSongs(
        _ request: SongDiscoveryAIExchange.Request,
        currentYear: Int,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitRemoteConsent: Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool
    ) async throws -> [SongDiscoverySuggestion] {
        let configuration = configuration.forGeneration(atLeast: 45)
        let routed = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .lyricsTranslation,
            regionContext: regionContext,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent
        )
        guard routed.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }
        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }
        // A list of thirty songs with reasons is a long answer.
        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.discoverSongs(request, currentYear: currentYear)
        }
    }

    /// Intent curation is plain text generation over aggregated library
    /// names, routed like new-song discovery.
    func curateListeningIntents(
        _ request: ListeningIntentAIExchange.Request,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitRemoteConsent: Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool
    ) async throws -> [ListeningIntentAIExchange.Draft] {
        let configuration = configuration.forGeneration(atLeast: 45)
        let routed = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .lyricsTranslation,
            regionContext: regionContext,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent
        )
        guard routed.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }
        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }
        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.curateListeningIntents(request)
        }
    }

    /// Album/artist intros are short text generation over library names,
    /// routed like tag cleanup and new-song discovery.
    func spokenChapters(
        _ request: SpokenChapterGeneration.Request,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitRemoteConsent: Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool
    ) async throws -> SpokenChapterGeneration.Answer {
        let configuration = configuration.forGeneration(atLeast: 90)
        let routed = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .lyricsTranslation,
            regionContext: regionContext,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent
        )
        guard routed.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }
        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }
        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.spokenChapters(request)
        }
    }

    func libraryInsight(
        _ request: LibraryInsightAIExchange.Request,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitRemoteConsent: Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool
    ) async throws -> LibraryInsightAIExchange.Answer {
        let configuration = configuration.forGeneration(atLeast: 30)
        let routed = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .lyricsTranslation,
            regionContext: regionContext,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent
        )
        guard routed.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }
        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }
        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.libraryInsight(request)
        }
    }

    /// 听歌状态解读同样是一小段文字生成，和简介走同一类服务。
    func listeningMood(
        _ request: ListeningMoodAIExchange.Request,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitRemoteConsent: Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool
    ) async throws -> ListeningMoodAIExchange.Answer {
        let configuration = configuration.forGeneration(atLeast: 30)
        let routed = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .lyricsTranslation,
            regionContext: regionContext,
            hasExplicitRemoteConsent: hasExplicitRemoteConsent
        )
        guard routed.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }
        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }
        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.listeningMood(request)
        }
    }

    func recommendations(
        _ request: AIRecommendationRequest,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitListeningContextConsent: Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool,
        onSelection: (@Sendable (AIRecommendationSelection) -> Void)? = nil
    ) async throws -> AIRecommendationPlan {
        // 限时按这次要挑多少条放宽:AI 歌单 25 首带推荐语,12 秒写不完。
        let configuration = configuration.forGeneration(
            atLeast: AIRecommendationTimeoutPolicy.generationFloor(for: request)
        )
        let candidates = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .recommendations,
            regionContext: regionContext,
            hasExplicitRemoteConsent: hasExplicitListeningContextConsent
        )
        guard candidates.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }

        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }
        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.recommendations(request, onSelection: onSelection)
        }
    }

    func transcribeAudio(
        _ request: AIAudioTranscriptionRequest,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitAudioUploadConsent: Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool
    ) async throws -> AIAudioTranscriptionResult {
        let candidates = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .audioTranscription,
            regionContext: regionContext,
            hasExplicitRemoteConsent: hasExplicitAudioUploadConsent
        )
        guard candidates.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }

        let provider = GeminiAudioTranscriptionProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            requestAuthorization: requestAuthorization
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }
        return try await provider.transcribeAudio(request)
    }

    private func withTimeout<Value: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        guard let nanoseconds = AIRequestTimeoutPolicy.nanoseconds(seconds) else {
            throw MusicIntelligenceError.invalidConfiguration
        }
        return try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: nanoseconds)
                throw MusicIntelligenceError.timedOut
            }
            guard let result = try await group.next() else {
                throw MusicIntelligenceError.timedOut
            }
            group.cancelAll()
            return result
        }
    }
}

/// 内置 AI 的额度:用量接口读一次铺满,之后每次功能调用的回复把那一行换成最新的。
@MainActor
@Observable
final class BuiltInAIQuotaModel {
    private(set) var overview: BuiltInAIQuotaOverview?
    private(set) var isLoading = false
    /// 一次都没读到;读到过之后再失败,照旧显示上次的数字。
    private(set) var loadFailed = false
    /// 上次从用量接口读全的时间;只有调用回复带来的零星数字时为 nil。
    @ObservationIgnored private var loadedAt: Date?

    func refresh(force: Bool, load: () async -> BuiltInAIQuotaOverview?) async {
        let now = Date()
        if !force, let loadedAt, let overview, !overview.isStale(now: now),
           now.timeIntervalSince(loadedAt) < 5 * 60 {
            return
        }
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        if let loaded = await load() {
            overview = loaded
            loadedAt = Date()
            loadFailed = false
        } else {
            loadFailed = overview == nil
        }
    }

    func record(_ quota: BuiltInAIFeatureQuota) {
        let now = Date()
        overview = overview.map { $0.applying(quota, at: now) } ?? BuiltInAIQuotaOverview(quota: quota, at: now)
        loadFailed = false
    }
}

/// 额度区块里的文字,三端共用。
enum BuiltInAIQuotaText {
    static func status(_ access: BuiltInAIQuotaAccess) -> String? {
        switch access {
        case .disabled: String(localized: "ai_settings_engine_none")
        case .needsConsent: String(localized: "ai_consent_status_not_agreed")
        case .unsupported: String(localized: "ai_primuse_relay_unsupported")
        case .ready: nil
        }
    }

    /// 中转的功能标识按 App 里的顺序排;后台建的接口排在后面。
    static let featureOrder = [
        "recommendations", "semantic_search", "lyrics_translation", "lyrics_romanization", "listening_intents",
        "listening_mood", "library_insight", "song_discovery", "tag_cleanup", "audio_transcription",
        "transcript_generation", "spoken_chapters", "lyric_alignment",
    ]

    static func title(for feature: BuiltInAIQuotaOverview.Feature) -> String {
        switch feature.id {
        case "recommendations": String(localized: "ai_enable_recommendations")
        case "semantic_search": String(localized: "ai_enable_semantic_search")
        case "lyrics_translation": String(localized: "lyrics_translation_title")
        case "lyrics_romanization": String(localized: "lyrics_romanization_feature_title")
        case "listening_intents": String(localized: "ai_feature_listening_intents")
        case "tag_cleanup": String(localized: "ai_feature_tag_cleanup")
        case "song_discovery": String(localized: "ai_song_discovery_title")
        case "library_insight": String(localized: "ai_feature_library_insight")
        case "spoken_chapters": String(localized: "chapter_generation_title")
        case "listening_mood": String(localized: "ai_feature_listening_mood")
        case "lyric_alignment": String(localized: "lyric_alignment_title")
        case "audio_transcription": String(localized: "ai_audio_transcription_title")
        case "transcript_generation": String(localized: "transcript_generation_title")
        default: feature.name ?? feature.id
        }
    }

    static func source(_ source: BuiltInAIPlanSource) -> String? {
        switch source {
        case .free: String(localized: "ai_quota_source_free")
        case .testflight: String(localized: "ai_quota_source_testflight")
        case .subscription: String(localized: "ai_quota_source_subscription")
        case .grant: String(localized: "ai_quota_source_grant")
        case .unknown: nil
        }
    }

    /// 套餐名和来源,例如「Plus · 订阅 · 2026年11月10日到期」。
    static func plan(_ overview: BuiltInAIQuotaOverview) -> String {
        let expires = overview.planExpiresAt.map { date in
            String(localized: "ai_quota_plan_expires \(date.formatted(date: .abbreviated, time: .omitted))")
        }
        return [overview.planName, source(overview.source), expires]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    static func remaining(_ counter: BuiltInAIQuotaCounter) -> String {
        counter.isExhausted
            ? String(localized: "ai_quota_used_up")
            : String(localized: "ai_quota_remaining \(counter.remaining) \(counter.limit)")
    }

    /// 本月次数和加量,放在每一行的第二行。
    static func detail(for feature: BuiltInAIQuotaOverview.Feature) -> String? {
        var parts: [String] = []
        if let month = feature.month {
            parts.append(String(localized: "ai_quota_month_remaining \(month.remaining) \(month.limit)"))
        }
        if let bonus = bonus(feature.today.bonus, kinds: feature.bonuses) {
            parts.append(bonus)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func bonus(_ amount: Int, kinds: [BuiltInAIQuotaBonus]) -> String? {
        guard amount > 0 else { return nil }
        return kinds.contains { $0.kind == .boost }
            ? String(localized: "ai_quota_bonus_boost \(amount)")
            : String(localized: "ai_quota_bonus_testflight \(amount)")
    }

    /// 正在进行的活动加量,或内测套餐。
    static func bonusBanner(_ overview: BuiltInAIQuotaOverview) -> String? {
        if let boost = overview.bonuses.first(where: { $0.kind == .boost }) {
            let ends = boost.endsAt?.formatted(date: .abbreviated, time: .shortened) ?? ""
            return String(localized: "ai_quota_boost_running \(boost.displayName) \(ends)")
        }
        if let testflight = overview.bonuses.first(where: { $0.kind == .testflight }) {
            return String(localized: "ai_quota_testflight_plan \(testflight.displayName)")
        }
        return nil
    }

    /// 额度说明,带上本地时间的每日重置时刻。
    static func footer(_ overview: BuiltInAIQuotaOverview?) -> String {
        let footer = String(localized: "ai_quota_footer")
        guard let resets = overview?.today?.resetsAt
            ?? overview?.features.compactMap(\.today.resetsAt).min() else { return footer }
        let time = resets.formatted(date: .omitted, time: .shortened)
        return String(localized: "ai_quota_resets_daily \(time)") + "\n" + footer
    }
}

/// 兑换码页的文字,三端共用。
enum BuiltInAIRedeemText {
    /// 成功后的说明:换到了什么、到什么时候、给了账号还是这台设备。
    static func success(_ redemption: AIRedeemCode.Redemption) -> String {
        let headline = redemption.expiresAt.map { date in
            String(localized: "ai_redeem_success_until \(redemption.planName) \(date.formatted(date: .abbreviated, time: .omitted))")
        } ?? String(localized: "ai_redeem_success \(redemption.planName)")
        let subject = redemption.subject == .account
            ? String(localized: "ai_redeem_subject_account")
            : String(localized: "ai_redeem_subject_device")
        return headline + "\n" + subject
    }

    static func message(for error: Error, now: Date = Date()) -> String {
        guard let failure = error as? AIRedeemCode.Failure else {
            return String(localized: "ai_redeem_error_other \("unknown_error")")
        }
        switch failure {
        case .malformed:
            return String(localized: "ai_redeem_error_malformed")
        case .notFound:
            return String(localized: "ai_redeem_error_not_found")
        case .alreadyRedeemed:
            return String(localized: "ai_redeem_error_redeemed")
        case .expired:
            return String(localized: "ai_redeem_error_expired")
        case .revoked:
            return String(localized: "ai_redeem_error_revoked")
        case .rateLimited(let retryAt):
            let date = AIRedeemCode.retryDate(retryAt: retryAt, now: now)
            // 默认解禁在下一个 UTC 零点,可能落在本地的另一天,所以带上日期。
            return String(localized: "ai_redeem_error_rate_limited \(date.formatted(date: .abbreviated, time: .shortened))")
        case .unavailable:
            return String(localized: "ai_redeem_error_unavailable")
        case .network:
            return String(localized: "ai_redeem_error_network")
        case .other(let code):
            return String(localized: "ai_redeem_error_other \(code)")
        }
    }
}
