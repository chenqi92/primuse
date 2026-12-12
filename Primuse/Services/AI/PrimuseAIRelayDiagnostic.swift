import DeviceCheck
import Foundation

enum PrimuseAIRelayDiagnosticCategory: Equatable, Sendable {
    case regionRestriction
    case deviceRegistration
    case serviceAuthentication
    case upstream
}

struct PrimuseAIRelayDiagnostic: Equatable, Sendable {
    var category: PrimuseAIRelayDiagnosticCategory
    var code: String
    /// 设备注册时 App Attest 被拒、StoreKit 兜底也没成:兜底那次的诊断码。
    var fallbackCode: String? = nil

    static func classify(_ error: Error) -> PrimuseAIRelayDiagnostic {
        let nsError = error as NSError
        if nsError.domain == DCError.errorDomain {
            return PrimuseAIRelayDiagnostic(
                category: .deviceRegistration,
                code: "app_attest_\(nsError.code)"
            )
        }
        if let urlError = error as? URLError {
            let code: String
            switch urlError.code {
            case .timedOut:
                code = "network_timeout"
            case .notConnectedToInternet, .networkConnectionLost,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                code = "network_unavailable"
            default:
                code = "network_error"
            }
            return PrimuseAIRelayDiagnostic(category: .upstream, code: code)
        }
        guard let relayError = error as? PrimuseAIRelayError else {
            return PrimuseAIRelayDiagnostic(category: .upstream, code: "unknown_error")
        }
        switch relayError {
        case .unsupportedDevice:
            return PrimuseAIRelayDiagnostic(
                category: .deviceRegistration,
                code: "unsupported_device"
            )
        case .credentialUnavailable:
            return PrimuseAIRelayDiagnostic(
                category: .deviceRegistration,
                code: "credential_unavailable"
            )
        case .credentialCorrupted:
            return PrimuseAIRelayDiagnostic(
                category: .deviceRegistration,
                code: "credential_corrupted"
            )
        case .credentialPersistenceFailed:
            return PrimuseAIRelayDiagnostic(
                category: .deviceRegistration,
                code: "credential_persistence_failed"
            )
        case .storeKitTransactionUnavailable:
            return PrimuseAIRelayDiagnostic(
                category: .deviceRegistration,
                code: "storekit_transaction_unavailable"
            )
        case .storeKitTransactionUnverified:
            return PrimuseAIRelayDiagnostic(
                category: .deviceRegistration,
                code: "storekit_transaction_unverified"
            )
        case .storeKitAuthenticationCancelled:
            return PrimuseAIRelayDiagnostic(
                category: .deviceRegistration,
                code: "storekit_authentication_cancelled"
            )
        case .invalidResponse:
            return PrimuseAIRelayDiagnostic(category: .upstream, code: "invalid_response")
        case .responseTooLarge:
            return PrimuseAIRelayDiagnostic(category: .upstream, code: "response_too_large")
        case .requestFailed(let statusCode, let code, _):
            let deviceRegistrationCodes: Set<String> = [
                "invalid_attestation",
                "invalid_app_attest_policy",
                "invalid_app_transaction",
                "storekit_enrollment_unavailable",
            ]
            let authenticationCodes: Set<String> = [
                "assertion_replayed",
                "expired_challenge",
                "feature_disabled",
                "feature_not_in_plan",
                "installation_blocked",
                "installation_mismatch",
                "installation_unavailable",
                "invalid_apple_app_id",
                "invalid_assertion",
                "invalid_challenge",
                "invalid_installation_token",
                "request_replayed",
            ]
            if deviceRegistrationCodes.contains(code) {
                return PrimuseAIRelayDiagnostic(category: .deviceRegistration, code: code)
            }
            if statusCode == 401 || statusCode == 403 || authenticationCodes.contains(code) {
                return PrimuseAIRelayDiagnostic(category: .serviceAuthentication, code: code)
            }
            return PrimuseAIRelayDiagnostic(category: .upstream, code: code)
        }
    }
}
