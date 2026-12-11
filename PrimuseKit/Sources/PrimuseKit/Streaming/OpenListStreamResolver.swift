import Foundation

/// Apple TV 上 OpenList 源的播放地址:`/d` 链接带签名,百度这类直链要特别 User-Agent 的存储
/// 一并给出播放头(非空时播放器走 resource loader 带上它)。每个源一份会话,地址或账号变了就换新的。
public actor OpenListStreamResolver: StreamResolver {
    private struct Configuration: Equatable {
        let host: String?
        let port: Int?
        let useSSL: Bool
        let basePath: String?
        let sourceUsername: String?
        let credential: SourceCredential?
    }

    private struct Entry {
        let configuration: Configuration
        let client: OpenListServiceClient
    }

    private var clients: [String: Entry] = [:]
    private let transport: OpenListRequestTransport?
    private let hooks: @Sendable (MusicSource) -> OpenListSessionHooks

    public init(
        transport: OpenListRequestTransport? = nil,
        hooks: @escaping @Sendable (MusicSource) -> OpenListSessionHooks = { _ in OpenListSessionHooks() }
    ) {
        self.transport = transport
        self.hooks = hooks
    }

    public func streamURL(for song: Song, source: MusicSource, credential: SourceCredential?) async throws -> URL {
        try await resolve(for: song, source: source, credential: credential).url
    }

    public func resolve(for song: Song, source: MusicSource, credential: SourceCredential?) async throws -> ResolvedStream {
        guard source.type == .openList else { throw StreamResolveError.unsupportedSourceType(source.type) }
        do {
            let link = try await client(source: source, credential: credential).playbackLink(for: song.filePath)
            return ResolvedStream(url: link.url, headers: link.headers)
        } catch {
            throw Self.streamError(from: error)
        }
    }

    public func invalidateSession(sourceID: String) async {
        guard let entry = clients.removeValue(forKey: sourceID) else { return }
        await entry.client.invalidateSession()
    }

    /// 电视端列目录也用这一份会话,登录与令牌和播放共用。
    public func client(source: MusicSource, credential: SourceCredential?) -> OpenListServiceClient {
        let configuration = Configuration(
            host: source.host, port: source.port, useSSL: source.useSsl, basePath: source.basePath,
            sourceUsername: source.username, credential: credential
        )
        if let entry = clients[source.id], entry.configuration == configuration { return entry.client }
        if let stale = clients.removeValue(forKey: source.id) {
            Task { await stale.client.invalidateSession() }
        }
        let client = OpenListServiceClient(
            source: source, credential: credential, hooks: hooks(source), transport: transport
        )
        clients[source.id] = Entry(configuration: configuration, client: client)
        return client
    }

    static func streamError(from error: Error) -> Error {
        guard let error = error as? OpenListServiceError else { return error }
        switch error {
        case .authenticationFailed, .guestAccessDisabled, .tooManyAttempts:
            return StreamResolveError.authFailed
        case .twoFactorRequired, .twoFactorRejected:
            return StreamResolveError.needs2FA
        case .invalidURL, .notOpenList, .invalidResponse:
            return StreamResolveError.cannotBuildURL
        case .badHTTPStatus(let status):
            return StreamResolveError.badServerResponse(status)
        case .passwordRequired, .permissionDenied, .notFound, .server:
            return error
        }
    }
}
