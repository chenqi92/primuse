import Foundation
import Testing
@testable import PrimuseKit

struct PalveniConnectSignInFailureTests {
    typealias Failure = PalveniConnectSignInFailure

    @Test func ticketErrorsFromPrimuseAIGetTheirOwnSentence() {
        #expect(Failure.primuseAI(status: 409, code: "account_link_required") == .primuseAIAccountLinkRequired)
        #expect(Failure.primuseAI(status: 503, code: "connect_tickets_not_configured") == .primuseAITicketsUnavailable)
        #expect(Failure.primuseAI(status: 401, code: "account_blocked") == .primuseAIAccountBlocked)
        // 设备验证:签名、挑战、安装凭据。
        for code in ["invalid_assertion", "assertion_replayed", "expired_challenge", "invalid_installation_token",
                     "installation_unavailable", "invalid_attestation", "installation_blocked"] {
            #expect(Failure.primuseAI(status: 401, code: code) == .primuseAIDeviceCheck(code: code))
        }
        // 限速:按状态码或错误码。
        #expect(Failure.primuseAI(status: 429, code: "edge_rate_limited") == .rateLimited)
        #expect(Failure.primuseAI(status: 429, code: "preauth_rate_limited") == .rateLimited)
        #expect(Failure.primuseAI(status: 429, code: "") == .rateLimited)
        // 认不出的原样带上状态和错误码。
        #expect(Failure.primuseAI(status: 500, code: "internal_error") == .primuseAIServer(status: 500, code: "internal_error"))
        #expect(Failure.primuseAI(status: 404, code: "app_unavailable") == .primuseAIServer(status: 404, code: "app_unavailable"))
    }

    @Test func pendingDeviceApprovalShowsOnlyTheGroupedPairingCode() {
        let code = "connect_pair_01ab23cd45ef6789"
        let failure = Failure.primuseAI(status: 403, code: code)
        #expect(failure.messageKey == "palveni_connect_device_approval_format")
        #expect(failure.detail == "01ab 23cd 45ef 6789")
        #expect(Failure.appleAccountLink(status: 403, code: code) == failure)
        #expect(!failure.suggestsAnotherWay)
        #expect(!failure.meansBuildHasNoUsableStoreReceipt)
    }

    @Test func onlyACompleteLowercasePairingCodeOnForbiddenIsRecognized() {
        let valid = "connect_pair_0123456789abcdef"
        for code in ["forbidden", "", "connect_pair_", String(valid.dropLast()), valid + "0",
                     "x" + valid, valid + "\n", valid + " ", "connect_pair_0123456789abcdeF",
                     "connect_pair_0123456789abcdeg", "connect_pair_０123456789abcdef"] {
            #expect(Failure.primuseAI(status: 403, code: code) == .primuseAIServer(status: 403, code: code))
        }
        #expect(Failure.primuseAI(status: 401, code: valid) == .primuseAIServer(status: 401, code: valid))
        #expect(Failure.primuseAI(status: 403, code: "account_blocked") == .primuseAIAccountBlocked)
        #expect(Failure.primuseAI(status: 403, code: "forbidden").detail == "HTTP 403 · forbidden")
    }

    @Test func appleAccountLinkFailuresSaySoAndNameDevelopmentBuilds() {
        // 开发版、没登记的测试版:服务端只回 invalid_app_transaction。
        #expect(Failure.appleAccountLink(status: 401, code: "invalid_app_transaction") == .appleAccountLink(.receiptRejected))
        #expect(Failure.appleAccountLink(status: 503, code: "storekit_enrollment_unavailable")
            == .appleAccountLink(.failed(code: "storekit_enrollment_unavailable")))
        // 关联时设备签名没过、限速、账号停用,和领票据时同一句。
        #expect(Failure.appleAccountLink(status: 401, code: "invalid_assertion") == .primuseAIDeviceCheck(code: "invalid_assertion"))
        #expect(Failure.appleAccountLink(status: 429, code: "edge_rate_limited") == .rateLimited)
        #expect(Failure.appleAccountLink(status: 401, code: "account_blocked") == .primuseAIAccountBlocked)
        #expect(Failure.appleAccountLink(status: 500, code: "oops") == .appleAccountLink(.failed(code: "HTTP 500 · oops")))
        #expect(Failure.appleAccountLink(status: 502, code: "") == .appleAccountLink(.failed(code: "HTTP 502")))
    }

    @Test func aMissingStoreReceiptOnADevelopmentBuildSaysTheBuildHasNone() {
        // 从 Xcode 装的开发版拿不到 AppTransaction:说这个版本没有,而不是让人去登录 App Store。
        #expect(Failure.storeReceiptMissing(channel: .development) == .appleAccountLink(.noStoreReceipt))
        #expect(Failure.storeReceiptMissing(channel: .testFlight) == .appleAccountLink(.storeReceiptUnavailable))
        #expect(Failure.storeReceiptMissing(channel: .appStore) == .appleAccountLink(.storeReceiptUnavailable))
    }

    @Test func onlyStoreReceiptProblemsSuggestAnotherWayToSignIn() {
        let suggesting: [Failure] = [
            .appleAccountLink(.noStoreReceipt), .appleAccountLink(.receiptRejected), .appleAccountLink(.storeReceiptUnavailable),
        ]
        for failure in Self.all {
            #expect(failure.suggestsAnotherWay == suggesting.contains(failure), "\(failure)")
        }
    }

    @Test func onlyABuildWithoutAnAcceptedReceiptIsRememberedAsSuch() {
        let remembered: [Failure] = [.appleAccountLink(.noStoreReceipt), .appleAccountLink(.receiptRejected)]
        for failure in Self.all {
            #expect(failure.meansBuildHasNoUsableStoreReceipt == remembered.contains(failure), "\(failure)")
        }
    }

    @Test func detailsCarryStatusAndCodeOnlyWhereTheSentenceHasAPlaceholder() {
        #expect(Failure.primuseAIServer(status: 500, code: "internal_error").detail == "HTTP 500 · internal_error")
        #expect(Failure.primuseAIServer(status: 502, code: "").detail == "HTTP 502")
        #expect(Failure.primuseAIDeviceCheck(code: "invalid_assertion").detail == "invalid_assertion")
        #expect(Failure.appleAccountLink(.failed(code: "x")).detail == "x")
        #expect(Failure.primuseAINetwork.detail == nil)
        #expect(Failure.appleAccountLink(.receiptRejected).detail == nil)
        for failure in Self.all {
            #expect(failure.messageKey.hasSuffix("_format") == (failure.detail != nil), "\(failure)")
        }
    }

    @Test func everyFailureHasItsOwnSentence() {
        let keys = Self.all.map(\.messageKey)
        #expect(Set(keys).count == keys.count)
        #expect(keys.allSatisfy { $0.hasPrefix("palveni_connect_") })
        // 连 Palveni Connect 时的错和别处同一句。
        #expect(Failure.connect(.network).messageKey == PalveniConnectFailure.network.messageKey)
    }

    static let all: [Failure] = [
        .primuseAINetwork, .primuseAIDeviceCheck(code: "c"), .primuseAIAccountLinkRequired, .primuseAITicketsUnavailable,
        .rateLimited, .primuseAIAccountBlocked, .deviceApprovalPending(pairingCode: "01ab 23cd 45ef 6789"),
        .primuseAIServer(status: 500, code: "c"), .primuseAIInvalidTicket,
        .appleAccountLink(.noStoreReceipt), .appleAccountLink(.receiptRejected),
        .appleAccountLink(.storeReceiptUnavailable), .appleAccountLink(.cancelled),
        .appleAccountLink(.failed(code: "c")), .exchangeRefused, .exchangeSignupClosed, .connect(.network),
    ]
}
