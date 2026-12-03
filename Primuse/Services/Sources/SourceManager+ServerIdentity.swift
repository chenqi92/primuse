import Foundation
import PrimuseKit

/// 连接检查里的「服务器身份」一步：可达之后、登录之前，免登录读一次身份并和本机记住的比。
/// 对不上时这一步失败，后面的登录不做，凭据不发。
extension SourceManager {
    struct ServerIdentityDiagnosticStep: Sendable {
        let target: ServerIdentityTarget

        var title: String { PMString("server_identity_diag_title") }

        /// 连接检查要现读，不用这个网络代次里缓存的结论。
        func run(title: String) async throws -> SourceDiagnosticCheck {
            do {
                let result = try await ServerIdentityGate.shared.verifyBeforeCredentials(
                    target,
                    fetcher: ServerIdentityAppTransport.fetcher,
                    refresh: true
                )
                return SourceDiagnosticCheck(
                    status: .passed,
                    title: title,
                    message: PMString(result == .firstUse ? "server_identity_diag_first_use" : "server_identity_diag_match")
                )
            } catch let mismatch as ServerIdentityMismatchError {
                return SourceDiagnosticCheck(
                    status: .failed,
                    title: title,
                    message: mismatch.localizedDescription,
                    suggestion: PMString("server_identity_diag_mismatch_suggestion")
                )
            }
        }
    }

    /// 这条线路要不要做这一步：协议有免登录身份、地址是私网、传输不认证服务器。
    nonisolated static func serverIdentityDiagnosticStep(
        source: MusicSource,
        candidate: SourceConnectionCandidate?
    ) -> ServerIdentityDiagnosticStep? {
        guard let kind = MediaServerSource.Kind(sourceType: source.type) else { return nil }
        let routed = candidate.map { source.applyingConnectionCandidate($0) } ?? source
        let baseURL = MediaServerSource.makeBaseURL(
            host: routed.host ?? "",
            port: routed.port,
            useSsl: routed.useSsl,
            basePath: routed.basePath
        )
        let target = MediaServerSource.serverIdentityTarget(sourceID: source.id, kind: kind, baseURL: baseURL)
        guard ServerIdentityPinPolicy.requiresCheck(
            scope: target.scope,
            transportAuthenticatesServer: target.transportAuthenticatesServer
        ) else { return nil }
        return ServerIdentityDiagnosticStep(target: target)
    }

    /// 连接检查的总步数里这一步占几步。
    nonisolated static func serverIdentityDiagnosticStepCount(
        source: MusicSource,
        candidate: SourceConnectionCandidate?
    ) -> Int {
        serverIdentityDiagnosticStep(source: source, candidate: candidate) == nil ? 0 : 1
    }
}
