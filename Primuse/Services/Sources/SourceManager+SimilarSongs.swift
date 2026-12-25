import Foundation
import PrimuseKit

/// 请服务器替一首歌找的相似歌曲，答案可能还在路上：头一次问要等服务器现找，十几秒到半分钟都有。
/// 能先等几秒，之后再接着等；不再有人拿着它，请求跟着断开。
@MainActor
final class ServerSimilarSongsRequest {
    typealias Requests = SlowAnswerRequests<Key, [String]>

    /// 同一首歌同时只问一次，几处一起点也共用一份答案。
    struct Key: Hashable, Sendable {
        let sourceID: String
        let songPath: String
        let limit: Int
    }

    enum Answer: Sendable {
        /// 服务器给的、曲库里有的歌，按它给的先后；没有推荐、不支持都是空的。
        case songs([Song])
        /// 还没答复，请求照常进行。
        case pending
        /// 问了几次都没等到，或者这个源现在根本连不上。
        case noAnswer
    }

    private let seed: Song
    private let limit: Int
    /// 源已经知道连不上时没有发请求，是 nil。
    private let ticket: Requests.Ticket?

    init(seed: Song, limit: Int, ticket: Requests.Ticket?) {
        self.seed = seed
        self.limit = limit
        self.ticket = ticket
    }

    /// 正在问的那几份的登记处。测试换成自己拨的钟。
    static func board(
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) -> Requests {
        Requests(
            policy: .similarSongs, deservesAnotherTry: { SimilarSongsReply.deservesAnotherTry($0) },
            now: now, sleep: sleep
        )
    }

    /// 给了 `seconds` 就最多等这么久；不给就等到有结果为止。
    func answer(in library: MusicLibrary, within seconds: TimeInterval? = nil) async -> Answer {
        guard let ticket else { return .noAnswer }
        let serverIDs: [String]
        do {
            if let seconds {
                guard let arrived = try await ticket.answer(within: seconds) else { return .pending }
                serverIDs = arrived
            } else {
                serverIDs = try await ticket.answer()
            }
        } catch {
            return SimilarSongsReply.gotNoAnswer(error) ? .noAnswer : .songs([])
        }
        return .songs(await Self.librarySongs(serverIDs, like: seed, limit: limit, in: library))
    }

    func cancel() { ticket?.cancel() }

    /// 等不及先走：请求照样走完，答案留给下一次。
    func leaveRunning() { ticket?.leaveRunning() }

    /// 服务器的歌曲 id 对回曲库：先只读 id 与路径找出是哪几首，再取这几首，不把整个源的歌都解出来。
    /// 目录还读不了（首次迁移）时没有相似歌曲可给。
    private static func librarySongs(
        _ serverIDs: [String], like seed: Song, limit: Int, in library: MusicLibrary
    ) async -> [Song] {
        guard !serverIDs.isEmpty, let reader = PlaybackCatalogAccess.reader(for: library) else { return [] }
        var skipped = library.dislikedSongIDs
        skipped.insert(seed.id)
        do {
            let idByServerID = try await reader.serverItemIndex(sourceID: seed.sourceID, wanting: Set(serverIDs))
            let songByID = try await reader.songsByID(idByServerID.values, visibility: .visible)
            let matched = serverIDs.compactMap { serverID -> Song? in
                guard let id = idByServerID[serverID], let song = songByID[id], song.isPlayable,
                      skipped.insert(id).inserted else { return nil }
                return song
            }
            return Array(matched.prefix(limit))
        } catch {
            if !(error is CancellationError) { plog("📻 Similar songs catalog read failed: \(error)") }
            return []
        }
    }
}

extension SourceManager {
    /// 请这首歌所在的服务器给相似歌曲（Navidrome / Subsonic `getSimilarSongs2`、Jellyfin / Emby `InstantMix`）。
    /// nil：人把源切到了离线、停用了，或者这种源没有这个接口（Plex），没有什么可等的。
    /// 已经知道现在连不上的源不发请求，直接算没等到答复；顺便让它现在就再探一次，人点「重试」时才有新结果。
    func requestServerSimilarSongs(for seed: Song, limit: Int) async -> ServerSimilarSongsRequest? {
        guard limit > 0, !isSourceManuallyOffline(seed.sourceID),
              let sources = try? await sourcesProvider(), !Task.isCancelled,
              let source = sources.first(where: { $0.id == seed.sourceID && !$0.isDeleted && $0.isEnabled }),
              source.type != .plex,
              let provider = connector(for: source) as? any ServerSimilarSongsConnector else { return nil }
        guard !isSourceOfflineOrUnreachable(seed.sourceID) else {
            recheckPlaybackSourceNow(seed.sourceID)
            return ServerSimilarSongsRequest(seed: seed, limit: limit, ticket: nil)
        }
        let path = seed.filePath
        let server = source.type.rawValue
        let key = ServerSimilarSongsRequest.Key(sourceID: seed.sourceID, songPath: path, limit: limit)
        let ticket = similarSongRequests.ask(key) {
            let startedAt = ProcessInfo.processInfo.systemUptime
            func elapsed() -> String { String(format: "%.1fs", ProcessInfo.processInfo.systemUptime - startedAt) }
            do {
                let ids = try await provider.fetchSimilarSongIDs(for: path, limit: limit)
                plog("📻 Similar songs: \(server) answered \(ids.count) in \(elapsed())")
                return ids
            } catch {
                let failure = error as NSError
                plog("📻 Similar songs: \(server) gave no list after \(elapsed()) error=\(failure.domain)/\(failure.code)")
                throw error
            }
        }
        return ServerSimilarSongsRequest(seed: seed, limit: limit, ticket: ticket)
    }
}

// MARK: - 多地址的源

/// 配了内外网几个地址的源经代理转发到当前线路。漏了这一项，它们的服务器推荐就一直是「没有」。
protocol RoutedSimilarSongsForwarding: RoutedConnectorProxy, ServerSimilarSongsConnector {}

extension RoutedSimilarSongsForwarding {
    func fetchSimilarSongIDs(for path: String, limit: Int) async throws -> [String] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerSimilarSongsConnector else { return [] }
            return try await provider.fetchSimilarSongIDs(for: path, limit: limit)
        }
    }
}

extension RoutedSubsonicConnector: RoutedSimilarSongsForwarding {}
extension RoutedMediaServerConnector: RoutedSimilarSongsForwarding {}
