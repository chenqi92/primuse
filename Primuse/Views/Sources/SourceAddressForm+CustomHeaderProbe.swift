import Foundation
import PrimuseKit

extension SourceAddressProbeController {
    /// 没有自定义头:原来那条什么证书都接受、什么秘密都不发的探测。
    /// 有自定义头:只走通过证书校验的 HTTPS(`SourceEndpointStrictProbeSession`);其余候选
    /// (明文 HTTP、证书不过)不发请求也不带头,那一行的结果是"没确定",表单沿用用户
    /// 写下的协议与端口,「仍然保存」照常可用。
    static func loader(
        session: SourceEndpointProbeSession,
        extraHeaders: (@Sendable (URL) -> [String: String])?,
        customHeaders: [SourceCustomHeader]
    ) -> SourceEndpointResolver.Loader {
        guard !customHeaders.isEmpty else { return session.loader(extraHeaders: extraHeaders) }
        return SourceEndpointStrictProbeSession(
            headers: customHeaders,
            pinnedTrust: userTrustedCertificate
        ).loader()
    }

    /// 用户已经在 App 里信任过的那张证书(同一个端点、指纹和固定下来的一致):
    /// 和正式连接用的 `SmartSSLDelegate` 同一份信任库,探测不另立规矩。
    static let userTrustedCertificate: SourceEndpointStrictProbeSession.PinnedTrust = { key, trust in
        guard SSLTrustStore.isTrustedSync(domain: key),
              let pinned = SSLTrustStore.pinnedFingerprintSync(domain: key),
              let info = SSLTrustStore.certificateInfo(domain: key, trust: trust) else { return false }
        return info.fingerprintSHA256 == pinned
    }
}
