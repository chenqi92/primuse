import Foundation

/// Palveni Connect 一键登录(Palveni 账号、Primuse AI 票据)失败时给用户看哪一句。
///
/// 一键登录分几步:先拿一张登录票据(Palveni 账号:网页上批准后到 palveni.com 换;Primuse AI:设备先要通过它的
/// 签名验证,没关联 Apple 账户时先关联),再把票据交给 Palveni Connect 换会话。哪一步、因为什么失败,用户看到的
/// 说法不同;App 层把各自的错误(网站和中转的错误码、StoreKit、App Attest、`ConnectError`)对应到这里。
/// 用户在网页登录窗口上取消不算失败,不到这里。
public enum PalveniConnectSignInFailure: Equatable, Sendable {
    /// 连不上 Primuse AI。
    case primuseAINetwork
    /// 这台设备没通过 Primuse AI 的设备验证(App Attest、请求签名、安装凭据);`code` 是诊断码。
    case primuseAIDeviceCheck(code: String)
    /// 设备还没关联 Apple 账户,关联也没有自动做成。
    case primuseAIAccountLinkRequired
    /// Primuse AI 那边还没配好签票据的密钥。
    case primuseAITicketsUnavailable
    /// 请求太频繁(限速)。
    case rateLimited
    case primuseAIAccountBlocked
    /// 其他服务端错误:HTTP 状态和错误码原样带上,用户报问题时能对上。
    case primuseAIServer(status: Int, code: String)
    /// 回来的票据不像样(空的、太长、没有到期时间)。
    case primuseAIInvalidTicket
    /// 关联 Apple 账户那一步失败。
    case appleAccountLink(AppleAccountLinkProblem)
    /// 连不上 palveni.com。
    case palveniNetwork
    /// 网页登录窗口没打开。
    case palveniWebSignInUnavailable
    /// palveni.com 没批准这次登录:授权码不对、过期、用过了,回调对不上,或者网页说请求不对。
    case palveniDenied
    /// 这个 Palveni 账号还不能登录 App:邮箱没验证,或者被停用。
    case palveniAccountUnavailable
    /// palveni.com 暂时签不了票据(还没配好、出错);HTTP 状态和错误码原样带上。
    case palveniUnavailable(status: Int, code: String)
    /// Palveni Connect 没接受票据(过期、用过了、账号停用)。
    case exchangeRefused
    /// Palveni Connect 现在不给这个身份开新账号。
    case exchangeSignupClosed
    /// 换会话时连 Palveni Connect 出的错,说法和别处一样。
    case connect(PalveniConnectFailure)

    public enum AppleAccountLinkProblem: Equatable, Sendable {
        /// 这个版本的 App 没有 App Store 购买凭证:从 Xcode 装的开发版拿不到 AppTransaction,也就关联不了。
        case noStoreReceipt
        /// 购买凭证交给 Primuse AI 后没通过验证(服务端只回 `invalid_app_transaction`:开发版、版本没登记的测试版、
        /// App 对不上都是这样)。
        case receiptRejected
        /// 这次没从 App Store 拿到购买凭证(没登录 App Store、StoreKit 暂时出错、设备取不到验证 id)。
        case storeReceiptUnavailable
        /// 用户取消了 App Store 登录。
        case cancelled
        /// 其他原因;`code` 是诊断码或服务端错误码。
        case failed(code: String)
    }

    /// 给用户看的说明(App 的 Localizable.strings)。带 `%@` 的键用 `detail` 填。
    public var messageKey: String {
        switch self {
        case .primuseAINetwork: "palveni_connect_ticket_network"
        case .primuseAIDeviceCheck: "palveni_connect_ticket_device_check_format"
        case .primuseAIAccountLinkRequired: "palveni_connect_ticket_link_required"
        case .primuseAITicketsUnavailable: "palveni_connect_ticket_not_configured"
        case .rateLimited: "palveni_connect_ticket_rate_limited"
        case .primuseAIAccountBlocked: "palveni_connect_ticket_account_blocked"
        case .primuseAIServer: "palveni_connect_ticket_server_format"
        case .primuseAIInvalidTicket: "palveni_connect_ticket_failed"
        case .appleAccountLink(let problem):
            switch problem {
            case .noStoreReceipt: "palveni_connect_ticket_no_store_receipt"
            case .receiptRejected: "palveni_connect_ticket_receipt_rejected"
            case .storeReceiptUnavailable: "palveni_connect_ticket_store_receipt_unavailable"
            case .cancelled: "palveni_connect_ticket_apple_link_cancelled"
            case .failed: "palveni_connect_ticket_apple_link_failed_format"
            }
        case .palveniNetwork: "palveni_connect_palveni_network"
        case .palveniWebSignInUnavailable: "palveni_connect_palveni_web_unavailable"
        case .palveniDenied: "palveni_connect_palveni_denied"
        case .palveniAccountUnavailable: "palveni_connect_palveni_account_unavailable"
        case .palveniUnavailable: "palveni_connect_palveni_unavailable_format"
        case .exchangeRefused: "palveni_connect_exchange_refused"
        case .exchangeSignupClosed: "palveni_connect_exchange_signup_closed"
        case .connect(let failure): failure.messageKey
        }
    }

    /// 填进说明里的那一小段(错误码、HTTP 状态);说明不带 `%@` 时为 nil。不含票据和凭据。
    public var detail: String? {
        switch self {
        case .primuseAIDeviceCheck(let code):
            return code
        case .primuseAIServer(let status, let code), .palveniUnavailable(let status, let code):
            return code.isEmpty ? "HTTP \(status)" : "HTTP \(status) · \(code)"
        case .appleAccountLink(.failed(let code)):
            return code
        default:
            return nil
        }
    }

    /// 这台设备、这个版本的 App 用不了 Primuse AI 登录:说明之后再提一句改用别的方式(哪几种看平台)。
    public var suggestsAnotherWay: Bool {
        switch self {
        case .appleAccountLink(.noStoreReceipt), .appleAccountLink(.receiptRejected),
             .appleAccountLink(.storeReceiptUnavailable):
            true
        default:
            false
        }
    }

    /// 这一次失败说明这个版本的 App 拿不出被认可的 App Store 购买凭证,同一个版本再试也一样:记下来,登录页先说明
    /// (`PalveniConnectSignInOptions.PrimuseAIAccess.missingStoreReceipt`)。「这次没拿到」不算。
    public var meansBuildHasNoUsableStoreReceipt: Bool {
        self == .appleAccountLink(.noStoreReceipt) || self == .appleAccountLink(.receiptRejected)
    }

    /// 到 palveni.com 换票据时网站回的错误。
    public static func palveniToken(_ failure: PalveniAccountAuthorization.TokenFailure) -> Self {
        switch failure {
        case .invalidRequest, .invalidClient, .invalidGrant: .palveniDenied
        case .accountUnavailable: .palveniAccountUnavailable
        case .unavailable: .palveniUnavailable(status: 503, code: "connect_unavailable")
        case .rateLimited: .rateLimited
        case .server(let status, let code): .palveniUnavailable(status: status, code: code)
        }
    }

    /// 领票据时 Primuse AI 回的错误(HTTP 状态和错误码)。
    public static func primuseAI(status: Int, code: String) -> Self {
        switch code {
        case "account_link_required": return .primuseAIAccountLinkRequired
        case "connect_tickets_not_configured": return .primuseAITicketsUnavailable
        case "account_blocked": return .primuseAIAccountBlocked
        default: break
        }
        if deviceCheckCodes.contains(code) { return .primuseAIDeviceCheck(code: code) }
        if status == 429 || code.hasSuffix("_rate_limited") || code.hasSuffix("_limit_exhausted")
            || code == "concurrency_limited" {
            return .rateLimited
        }
        return .primuseAIServer(status: status, code: code)
    }

    /// 关联 Apple 账户(`/v1/account/link`)时 Primuse AI 回的错误。
    public static func appleAccountLink(status: Int, code: String) -> Self {
        switch code {
        // 凭据验证不过的各种原因(从 Xcode 装的、版本没登记、App 对不上)服务端只回这一个码。
        case "invalid_app_transaction": return .appleAccountLink(.receiptRejected)
        case "storekit_enrollment_unavailable": return .appleAccountLink(.failed(code: code))
        default: break
        }
        let general = primuseAI(status: status, code: code)
        if case .primuseAIServer = general {
            return .appleAccountLink(.failed(code: code.isEmpty ? "HTTP \(status)" : "HTTP \(status) · \(code)"))
        }
        return general
    }

    /// 本机没从 StoreKit 拿到能用的 App Store 购买凭证(AppTransaction 取不到或验不过、设备没有验证 id)。
    /// 开发版本来就没有,说「这个版本没有」;其他渠道是这一次没拿到,说「请确认已登录 App Store」。
    public static func storeReceiptMissing(channel: AppDistributionChannel) -> Self {
        channel == .development ? .appleAccountLink(.noStoreReceipt) : .appleAccountLink(.storeReceiptUnavailable)
    }

    /// Primuse AI 用来判定「设备验证没过」的错误码(注册、签名、安装凭据)。
    static let deviceCheckCodes: Set<String> = [
        "invalid_attestation",
        "invalid_app_attest_policy",
        "storekit_enrollment_unavailable",
        "assertion_replayed",
        "expired_challenge",
        "installation_blocked",
        "installation_mismatch",
        "installation_unavailable",
        "invalid_assertion",
        "invalid_challenge",
        "invalid_installation_token",
        "request_replayed",
    ]
}
