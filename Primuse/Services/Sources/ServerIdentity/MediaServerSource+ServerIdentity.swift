import Foundation
import PrimuseKit

/// Jellyfin / Emby / Plex 连接器在发凭据之前核对服务器身份、登录成功后记住它
/// （`ServerIdentityGate`）。每个网络代次只核对一次：`connect()` 在新代次上重新验证线路
/// 或重新登录时才走到这里，同一代次里的请求不再多一次往返。
extension MediaServerSource {
    /// 私网明文线路上先免登录读一次身份；不是之前那台就抛 `ServerIdentityMismatchError`，
    /// 令牌、密码、API key 一个都不发。
    static func verifyServerIdentity(
        sourceID: String,
        kind: Kind,
        baseURL: URL,
        loader: RequestDataLoader?
    ) async throws {
        let target = serverIdentityTarget(sourceID: sourceID, kind: kind, baseURL: baseURL)
        do {
            try await ServerIdentityGate.shared.verifyBeforeCredentials(
                target,
                fetcher: ServerIdentityAppTransport.checkFetcher(loader: loader)
            )
        } catch let mismatch as ServerIdentityMismatchError {
            plog("🛡️ Server identity mismatch source=\(sourceID.prefix(8)) kind=\(kind) address=\(mismatch.address); credentials withheld")
            throw mismatch
        }
    }

    /// 登录或线路验证成功之后调。不等网络：核对过的线路直接记下，其余线路在后台读一次。
    static func noteServerIdentityAuthenticated(sourceID: String, kind: Kind, baseURL: URL) async {
        await ServerIdentityGate.shared.noteAuthenticated(
            serverIdentityTarget(sourceID: sourceID, kind: kind, baseURL: baseURL),
            fetcher: ServerIdentityAppTransport.fetcher
        )
    }

    /// 连接器的会话按系统证书或用户固定过的证书校验（`SmartSSLDelegate`），所以 https
    /// 本身就认证了服务器。
    static func serverIdentityTarget(sourceID: String, kind: Kind, baseURL: URL) -> ServerIdentityTarget {
        ServerIdentityTarget(
            sourceID: sourceID,
            sourceType: kind.sourceType,
            baseURL: baseURL,
            transportAuthenticatesServer: baseURL.scheme?.lowercased() == "https"
        )
    }
}

extension MediaServerSource {
    /// 上次启动存下的登录：在这条线路上读一次媒体库列表，通了、服务器也认才用。令牌和播放地址
    /// 一样写在查询里，不动连接器手里的状态。连不上就抛，和密码登录连不上一样换下一条线路。
    func accepts(savedLogin saved: SourceLoginSessionStore.Session) async throws -> Bool {
        do {
            _ = try await performRequest(
                path: saved.userID.map { "/Users/\($0)/Views" } ?? "/System/Info",
                queryItems: MediaServerStreamResolver.tokenQueryNames(emby: kind == .emby)
                    .map { URLQueryItem(name: $0, value: saved.token) },
                requiresAuth: false
            )
            return true
        } catch SourceError.authenticationFailed {
            return false
        }
    }
}

extension MediaServerSource.Kind {
    var sourceType: MusicSourceType {
        switch self {
        case .jellyfin: return .jellyfin
        case .emby: return .emby
        case .plex: return .plex
        }
    }
}
