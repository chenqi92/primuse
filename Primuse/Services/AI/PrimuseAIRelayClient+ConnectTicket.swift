import Foundation

/// primuse-ai 签发的 Palveni Connect 登录票据:按这台设备关联的 Apple 账号签,五分钟内有效,交给
/// Palveni Connect 换会话(`ConnectClient.exchange(provider: "primuse-ai", ticket:)`)。票据是登录凭据,
/// 不存盘、不写日志。
struct PrimuseAIConnectTicket: Sendable, Equatable {
    let ticket: String
    let expiresAt: Date
    let audience: String
}

/// 领票据前关联 Apple 账号那一步失败了;原来的错误挂在下面。设置页据此说「关联没成」,而不是「票据没领到」。
struct PrimuseAIConnectTicketAccountLinkError: Error {
    let underlying: any Error
}

extension PrimuseAIRelayClient {
    /// 领一张票据。签名方式与别的设备请求相同(挑战用途 connect),这台设备还没注册过时先注册;设备还没
    /// 关联 Apple 账号时(409 `account_link_required`)用 App Store 签名交易关联一次再领(用途 account)。关联那一步的错误
    /// 包成 `PrimuseAIConnectTicketAccountLinkError` 抛出。
    ///
    /// 这里不看内置 AI 的开关和同意:远程访问是单独的功能,只由 `PalveniConnectService` 在调用前核对它自己的同意
    /// (`hasRemoteAccessConsent`,同意页上写明了会发这台设备的标识和 App Store 下载记录)。别处不要调它。
    func connectTicket() async throws -> PrimuseAIConnectTicket {
        do {
            return try await requestConnectTicket()
        } catch PrimuseAIRelayError.requestFailed(409, "account_link_required", _) {
            do {
                try await linkAppleAccountForConnectTicket()
            } catch {
                throw PrimuseAIConnectTicketAccountLinkError(underlying: error)
            }
            return try await requestConnectTicket()
        }
    }

    private func requestConnectTicket() async throws -> PrimuseAIConnectTicket {
        let output: ConnectTicketOutput = try await performFeature(
            path: "/v1/connect/ticket",
            purpose: "connect",
            input: ConnectTicketInput(),
            allowsStoreKitRefresh: true
        )
        let ticket = output.ticket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ticket.isEmpty, ticket.utf8.count <= 4_096, output.expiresAt > 0 else {
            throw PrimuseAIRelayError.invalidResponse
        }
        return PrimuseAIConnectTicket(
            ticket: ticket,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(output.expiresAt)),
            audience: output.audience
        )
    }

    private func linkAppleAccountForConnectTicket() async throws {
        let material = try await storeKitEnrollmentProvider.enrollmentMaterial(allowsRefresh: true)
        let _: ConnectTicketAccountLinkOutput = try await performFeature(
            path: "/v1/account/link",
            purpose: "account",
            input: ConnectTicketAccountLinkInput(
                appTransactionJWS: material.appTransactionJWS,
                deviceVerificationID: material.deviceVerificationID
            )
        )
    }
}

/// 目前没有参数,发空对象。
private struct ConnectTicketInput: Encodable, Sendable {}

private struct ConnectTicketOutput: Decodable, Sendable {
    var ticket: String
    var expiresAt: Int64
    var audience: String

    private enum CodingKeys: String, CodingKey {
        case ticket
        case expiresAt = "expires_at"
        case audience
    }
}

private struct ConnectTicketAccountLinkInput: Encodable, Sendable {
    var appTransactionJWS: String
    var deviceVerificationID: String

    private enum CodingKeys: String, CodingKey {
        case appTransactionJWS = "app_transaction_jws"
        case deviceVerificationID = "device_verification_id"
    }
}

/// 关联结果里的账号摘要用不到,只确认成功。
private struct ConnectTicketAccountLinkOutput: Decodable, Sendable {}
