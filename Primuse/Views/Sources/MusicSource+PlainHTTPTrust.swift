import Foundation
import PrimuseKit

extension MusicSource {
    /// 这个源要走、而用户还没点头的明文 HTTP 地址;没有就是 nil。扫描和整源下载开始前先问这一次。
    @MainActor
    var untrustedPlainHTTPTarget: String? {
        let routedSources: [MusicSource]
        if connectionConfiguration != nil {
            routedSources = connectionCandidates.map {
                applyingConnectionCandidate($0)
            }
        } else {
            routedSources = [self]
        }

        for routedSource in routedSources {
            let usesHTTP: Bool
            switch routedSource.type {
            case .synology, .synologyAudioStation:
                usesHTTP = routedSource.effectiveSynologyConnectionMode == .address
            case .qnap, .ugreen, .fnos, .webdav, .openList, .s3,
                 .jellyfin, .emby, .plex,
                 .subsonic, .navidrome, .airsonic, .gonic, .zspace,
                 .daoliyu, .audiobookshelf, .tingReader:
                usesHTTP = true
            case .fnMusic:
                usesHTTP = routedSource.effectiveFnMusicConnectionMode == .address
            default:
                usesHTTP = false
            }
            guard usesHTTP,
                  let url = NetworkURLBuilder.baseURL(
                      host: routedSource.host ?? "",
                      scheme: routedSource.useSsl ? "https" : "http",
                      port: routedSource.port
                  ),
                  TrustedHTTPTransport.requiresPlainSocket(for: url),
                  let target = TrustedHTTPTransport.trustTarget(for: url),
                  !SSLTrustStore.shared.allowsInsecureHTTP(domain: target) else {
                continue
            }
            return target
        }
        return nil
    }
}
