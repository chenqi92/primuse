import DeviceCheck
import Foundation
import PalveniConnect
import PrimuseKit

/// 一键登录失败时说清是哪一步、因为什么:把网站、中转、StoreKit、App Attest 和 `ConnectError` 的错误对应到
/// `PalveniConnectSignInFailure`,日志里写全错误码和 HTTP 状态(不写票据和凭据)。
extension PalveniConnectService {
    /// 用 Primuse AI 登录或关联失败时给用户看的一句话。
    nonisolated static func ticketSignInMessage(for error: any Error) -> String {
        guard let failure = ticketSignInFailure(for: error) else {
            return PalveniConnectEndpointPool.message(for: error)
        }
        return signInMessage(for: failure)
    }

    nonisolated static func signInMessage(for failure: PalveniConnectSignInFailure) -> String {
        let key = String.LocalizationValue(failure.messageKey)
        let text = failure.detail.map { String(format: String(localized: key), $0) } ?? String(localized: key)
        guard failure.suggestsAnotherWay else { return text }
        // 这个版本用不了 Primuse AI 登录:接着说能改用哪几种(电视上没有 Palveni 账号登录)。
        #if os(tvOS)
        return text + String(localized: "palveni_connect_sign_in_other_way_password")
        #else
        return text + String(localized: "palveni_connect_sign_in_other_way_palveni")
        #endif
    }

    /// 认不出的错误(例如钥匙串写不进去)为 nil,照旧用它自己的说明。
    nonisolated static func ticketSignInFailure(for error: any Error) -> PalveniConnectSignInFailure? {
        if let link = error as? PrimuseAIConnectTicketAccountLinkError {
            return appleAccountLinkFailure(for: link.underlying)
        }
        if let connectError = error as? ConnectError {
            return exchangeFailure(for: connectError)
        }
        if error is URLError { return .primuseAINetwork }
        if let relay = error as? PrimuseAIRelayError {
            if let receipt = storeReceiptFailure(for: relay) { return receipt }
            switch relay {
            case .requestFailed(let status, let code, _):
                return .primuseAI(status: status, code: code)
            case .invalidResponse, .responseTooLarge:
                return .primuseAIInvalidTicket
            default:
                // 设备注册、App Attest 签名、安装凭据。
                return .primuseAIDeviceCheck(code: PrimuseAIRelayDiagnostic.classify(relay).code)
            }
        }
        if (error as NSError).domain == DCError.errorDomain {
            return .primuseAIDeviceCheck(code: PrimuseAIRelayDiagnostic.classify(error).code)
        }
        return nil
    }

    /// 把票据换成会话时 Palveni Connect 回的错。
    nonisolated static func exchangeFailure(for error: ConnectError) -> PalveniConnectSignInFailure {
        switch error {
        case .Unauthorized: .exchangeRefused
        case .Forbidden: .exchangeSignupClosed
        default: .connect(PalveniConnectEndpointPool.failure(for: error))
        }
    }

    /// 关联 Apple 账号(`/v1/account/link`)那一步的错。
    nonisolated static func appleAccountLinkFailure(for error: any Error) -> PalveniConnectSignInFailure {
        if error is URLError { return .primuseAINetwork }
        guard let relay = error as? PrimuseAIRelayError else {
            return .appleAccountLink(.failed(code: PrimuseAIRelayDiagnostic.classify(error).code))
        }
        if let receipt = storeReceiptFailure(for: relay) { return receipt }
        if case .requestFailed(let status, let code, _) = relay {
            return .appleAccountLink(status: status, code: code)
        }
        return .appleAccountLink(.failed(code: PrimuseAIRelayDiagnostic.classify(relay).code))
    }

    /// 本机从 StoreKit 拿购买凭证那一步的错(关联 Apple 账号时,或者 App Attest 用不了、走 StoreKit 注册时)。
    /// 开发版拿不到 AppTransaction,说「这个版本没有购买凭证」;其他渠道说「这次没拿到」。
    nonisolated static func storeReceiptFailure(for relay: PrimuseAIRelayError) -> PalveniConnectSignInFailure? {
        switch relay {
        case .storeKitTransactionUnavailable, .storeKitTransactionUnverified, .unsupportedDevice:
            return .storeReceiptMissing(channel: Bundle.main.distributionChannel)
        case .storeKitAuthenticationCancelled:
            return .appleAccountLink(.cancelled)
        default:
            return nil
        }
    }

    /// 记下的「拿不出购买凭证」那个版本(`palveniConnect.storeReceiptMissingBuild`)。
    static let storeReceiptMissingBuildKey = "palveniConnect.storeReceiptMissingBuild"

    /// 「短版本(构建号)」:换了版本,之前记下的就不算了。
    nonisolated static var currentBuild: String {
        "\(Bundle.main.appVersion)(\(Bundle.main.appBuildNumber))"
    }

    /// 用 Primuse AI 登录或关联之后:这个版本拿不出被认可的购买凭证就记下来,登录页先说明;成功了就忘掉。
    /// 别的失败(网络、服务端)不改记录。
    func rememberStoreReceiptOutcome(of error: (any Error)?) {
        if let error {
            guard Self.ticketSignInFailure(for: error)?.meansBuildHasNoUsableStoreReceipt == true else { return }
            defaults.set(Self.currentBuild, forKey: Self.storeReceiptMissingBuildKey)
            primuseAIStoreReceiptMissing = true
        } else if primuseAIStoreReceiptMissing || defaults.object(forKey: Self.storeReceiptMissingBuildKey) != nil {
            defaults.removeObject(forKey: Self.storeReceiptMissingBuildKey)
            primuseAIStoreReceiptMissing = false
        }
    }

    /// 日志里的一行:哪一步、错误的 case 名、HTTP 状态和错误码,以及 App 的分发渠道。不含票据和凭据。
    nonisolated static func logDescription(for error: any Error) -> String {
        "\(errorDescription(for: error)) channel=\(Bundle.main.distributionChannel.rawValue)"
    }

    private nonisolated static func errorDescription(for error: any Error) -> String {
        if let link = error as? PrimuseAIConnectTicketAccountLinkError {
            return "stage=apple-account-link " + errorDescription(for: link.underlying)
        }
        if let relay = error as? PrimuseAIRelayError {
            if case .requestFailed(let status, let code, _) = relay {
                return "PrimuseAIRelayError.requestFailed status=\(status) code=\(code.isEmpty ? "-" : code)"
            }
            return "PrimuseAIRelayError.\(relay)"
        }
        if let urlError = error as? URLError {
            return "URLError code=\(urlError.code.rawValue)"
        }
        if let token = error as? PalveniAccountAuthorization.TokenFailure {
            return "PalveniAccountAuthorization.TokenFailure.\(token)"
        }
        if let signIn = error as? PalveniAccountSignInError {
            return "PalveniAccountSignInError.\(signIn)"
        }
        if let connectError = error as? ConnectError {
            return "ConnectError.\(connectError)"
        }
        let nsError = error as NSError
        return "\(type(of: error)) domain=\(nsError.domain) code=\(nsError.code)"
    }
}
