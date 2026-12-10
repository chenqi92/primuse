import Foundation

/// 评论服务经 Palveni Connect 访问:请求地址照常按评论地址拼好,再把协议、主机和端口换成本机隧道的。
/// 端口只在本进程内有效,不写回服务配置。
public extension CommentAPIServerPolicy {
    /// 换成 `<绑定的协议>://127.0.0.1:<端口>`,路径和参数不变;端口为 0、绑定的协议不是 http/https
    /// 或地址没有主机时为 nil。
    static func tunneledRequestURL(_ url: URL, binding: PalveniConnectBinding, port: UInt16) -> URL? {
        guard port > 0,
              let scheme = binding.normalizedScheme,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.isEmpty == false
        else { return nil }
        components.scheme = scheme
        components.host = PalveniConnectBinding.loopbackHost
        components.port = Int(port)
        components.user = nil
        components.password = nil
        return components.url
    }

    /// 经隧道用 HTTPS 时按哪个主机名校验证书:绑定里记的原主机名,没有时用评论地址自己的主机名;
    /// 不用 HTTPS 时为 nil。
    static func tunnelTLSValidationHostname(originalURL: URL, binding: PalveniConnectBinding) -> String? {
        guard binding.usesTLS else { return nil }
        return binding.tlsValidationHostname ?? originalURL.host.flatMap(InsecureHTTPHostPolicy.normalizedHost)
    }
}

public extension CommentAPIServer {
    /// 选了能用的 Palveni Connect 服务。
    var usablePalveniConnectBinding: PalveniConnectBinding? {
        guard let palveniConnect, palveniConnect.isUsable else { return nil }
        return palveniConnect
    }
}
