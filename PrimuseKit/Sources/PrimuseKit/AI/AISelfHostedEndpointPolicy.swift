import Foundation

/// 自己在本机或局域网架的模型服务。地址是本机/局域网,或者用的是 Ollama 的默认端口
/// (映射到外网时多半也保留它)。
public enum AISelfHostedEndpointPolicy {
    public static let ollamaDefaultPort = 11434

    public static func isSelfHosted(configuration: AIRemoteProviderConfiguration) -> Bool {
        guard let baseURL = try? AIRemoteEndpointPolicy.validatedBaseURL(
            configuration.baseURL,
            allowInsecureLocalHTTP: configuration.allowInsecureLocalHTTP
        ), let host = baseURL.host else { return false }
        return InsecureHTTPHostPolicy.isLocalNetworkHost(host)
            || baseURL.port == ollamaDefaultPort
    }

    /// Ollama 自己的服务:官方云端,或者默认端口上的那台。
    public static func isOllama(configuration: AIRemoteProviderConfiguration) -> Bool {
        guard let baseURL = try? AIRemoteEndpointPolicy.validatedBaseURL(
            configuration.baseURL,
            allowInsecureLocalHTTP: configuration.allowInsecureLocalHTTP
        ), let host = baseURL.host?.lowercased() else { return false }
        return host == "ollama.com" || host.hasSuffix(".ollama.com")
            || baseURL.port == ollamaDefaultPort
    }

    /// 生成时要不要带上关思考的字段。会思考的模型不关的话,输出额度全花在思考上,正文是空的。
    /// Ollama 的三种接口都认;别的自托管服务只确认过 Chat Completions。
    public static func takesThinkingControl(configuration: AIRemoteProviderConfiguration) -> Bool {
        switch configuration.apiStyle {
        case .chatCompletions: isOllama(configuration: configuration) || isSelfHosted(configuration: configuration)
        case .responses, .anthropicMessages: isOllama(configuration: configuration)
        case .geminiGenerateContent: false
        }
    }
}
