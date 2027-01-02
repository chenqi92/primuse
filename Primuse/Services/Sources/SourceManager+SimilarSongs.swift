import Foundation
import PrimuseKit

/// 服务器推荐的一首:它在服务器上的 id,和随答复给的资料。只给 id 的服务器没有资料。
struct ServerSimilarSong: Sendable {
    let id: String
    var song: Song?
}

/// 答复里连歌曲资料一起给的(Subsonic / Navidrome)。不在资料库里的歌靠它才放得了。
protocol ServerSimilarSongDetailsConnector: ServerSimilarSongsConnector {
    func fetchSimilarSongs(for path: String, limit: Int) async throws -> [ServerSimilarSong]
}

/// 请服务器替一首歌找的相似歌曲，答案可能还在路上：头一次问要等服务器现找，十几秒到半分钟都有。
/// 能先等几秒，之后再接着等；不再有人拿着它，请求跟着断开。
@MainActor
final class ServerSimilarSongsRequest {
    typealias Requests = SlowAnswerRequests<Key, [ServerSimilarSong]>

    /// 同一首歌同时只问一次，几处一起点也共用一份答案。
    struct Key: Hashable, Sendable {
        let sourceID: String
        let songPath: String
        let limit: Int
    }

    enum Answer: Sendable {
        /// 服务器给的、曲库里有的歌（`takesUnindexed` 时连同没有的），按它给的先后；没有推荐、不支持都是空的。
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
    private let isSourceReachable: @MainActor () -> Bool

    init(seed: Song, limit: Int, ticket: Requests.Ticket?, isSourceReachable: @escaping @MainActor () -> Bool = { false }) {
        self.seed = seed
        self.limit = limit
        self.ticket = ticket
        self.isSourceReachable = isSourceReachable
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
    /// `takesUnindexed`：不在资料库里的也给（只排进队列，不写资料库），与 `queued` 里同名同艺人的不再给。
    func answer(
        in library: MusicLibrary, within seconds: TimeInterval? = nil,
        takesUnindexed: Bool = false, besides queued: @MainActor () -> [Song] = { [] }
    ) async -> Answer {
        guard let ticket else { return .noAnswer }
        let recommended: [ServerSimilarSong]
        do {
            if let seconds {
                guard let arrived = try await ticket.answer(within: seconds) else { return .pending }
                recommended = arrived
            } else {
                recommended = try await ticket.answer()
            }
        } catch {
            return SimilarSongsReply.gotNoAnswer(error) ? .noAnswer : .songs([])
        }
        return .songs(await songs(recommended, in: library, takesUnindexed: takesUnindexed, besides: queued))
    }

    func cancel() { ticket?.cancel() }

    /// 等不及先走：请求照样走完，答案留给下一次。
    func leaveRunning() { ticket?.leaveRunning() }

    /// 服务器的歌曲 id 对回曲库：先只读 id 与路径找出是哪几首，再取这几首，不把整个源的歌都解出来。
    /// 目录还读不了（首次迁移）时没有相似歌曲可给：分不清哪些是不在库里的、哪些是藏起来的。
    private func songs(
        _ recommended: [ServerSimilarSong], in library: MusicLibrary, takesUnindexed: Bool, besides queued: @MainActor () -> [Song]
    ) async -> [Song] {
        guard !recommended.isEmpty, let reader = PlaybackCatalogAccess.reader(for: library) else { return [] }
        do {
            let idByServerID = try await reader.serverItemIndex(sourceID: seed.sourceID, wanting: Set(recommended.map(\.id)))
            let songByID = try await reader.songsByID(idByServerID.values, visibility: .visible)
            guard !Task.isCancelled else { return [] }
            // 查目录的这会儿听的人可能刚标了不喜欢：查完再看，不用查之前的那一份。
            var skipped = library.dislikedSongIDs
            skipped.insert(seed.id)
            var recordings = takesUnindexed ? Set((queued() + [seed] + songByID.values).compactMap(Self.recordingKey)) : []
            let matched = recommended.compactMap { item -> Song? in
                // 目录里有这一首，可是看不见（藏起来了、来源停用了）：不当成不在库里的。
                if let id = idByServerID[item.id] {
                    guard let song = songByID[id], song.isPlayable, skipped.insert(id).inserted else { return nil }
                    return song
                }
                guard takesUnindexed, let song = item.song, canQueueUnindexed(song, in: library),
                      skipped.insert(song.id).inserted else { return nil }
                if let recording = Self.recordingKey(song), !recordings.insert(recording).inserted { return nil }
                return song
            }
            return Array(matched.prefix(limit))
        } catch {
            if !(error is CancellationError) { plog("📻 Similar songs catalog read failed: \(error)") }
            return []
        }
    }

    /// 不在资料库里的这一首此刻能不能直接放：得是同一台服务器上的，连得上、没停用，也不是听的人删掉或从本机移除的。
    private func canQueueUnindexed(_ song: Song, in library: MusicLibrary) -> Bool {
        song.sourceID == seed.sourceID && song.isPlayable && isSourceReachable()
            && !library.disabledPlaybackSourceIDs.contains(song.sourceID)
            && library.storedSong(id: song.id) == nil && !library.isBlockedFromLibrary(song)
    }

    /// 是不是同一个录音：重制、feat. 这类说明不算另一个；现场、混音、伴奏这些是，连附注一起比，两场现场、
    /// 两个人的混音也各留各的。不知道艺人的认不准，是 nil。
    nonisolated static func recordingKey(_ song: Song) -> String? {
        let artists = ExternalTrackMatchPolicy.artistTokens(song.artistName ?? "").sorted()
        let (core, markers) = ExternalTrackMatchPolicy.splitTitle(song.title)
        let title = markers.isEmpty && !core.isEmpty ? core : ExternalTrackMatchPolicy.normalize(song.title)
        guard !artists.isEmpty, !title.isEmpty else { return nil }
        return ([title] + artists).joined(separator: "\u{1f}")
    }
}

extension SourceManager {
    /// 请这首歌所在的服务器给相似歌曲（Navidrome / Subsonic `getSimilarSongs2`、Jellyfin / Emby `InstantMix`）。
    /// nil：人把源切到了离线、停用了，或者这种源没有这个接口（Plex），没有什么可等的。
    /// 已经知道现在连不上的源不发请求，直接算没等到答复；顺便让它现在就再探一次，人点「重试」时才有新结果。
    /// `needsDetails`：只问答复里带歌曲资料的那几种（Subsonic / Navidrome），别的当作没有这个接口。
    func requestServerSimilarSongs(for seed: Song, limit: Int, needsDetails: Bool = false) async -> ServerSimilarSongsRequest? {
        guard limit > 0, !isSourceManuallyOffline(seed.sourceID),
              let sources = try? await sourcesProvider(), !Task.isCancelled,
              let source = sources.first(where: { $0.id == seed.sourceID && !$0.isDeleted && $0.isEnabled }),
              source.type != .plex,
              let provider = connector(for: source) as? any ServerSimilarSongsConnector,
              !needsDetails || provider is any ServerSimilarSongDetailsConnector else { return nil }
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
                let songs = try await provider.similarSongs(for: path, limit: limit)
                plog("📻 Similar songs: \(server) answered \(songs.count) in \(elapsed())")
                return songs
            } catch {
                let failure = error as NSError
                plog("📻 Similar songs: \(server) gave no list after \(elapsed()) error=\(failure.domain)/\(failure.code)")
                throw error
            }
        }
        return ServerSimilarSongsRequest(seed: seed, limit: limit, ticket: ticket) { [weak self] in
            self?.isSourceOfflineOrUnreachable(seed.sourceID) == false
        }
    }
}

extension ServerSimilarSongsConnector {
    /// 给得出资料的连资料一起要，给不出的只有 id。
    func similarSongs(for path: String, limit: Int) async throws -> [ServerSimilarSong] {
        if let provider = self as? any ServerSimilarSongDetailsConnector {
            return try await provider.fetchSimilarSongs(for: path, limit: limit)
        }
        return try await fetchSimilarSongIDs(for: path, limit: limit).map { ServerSimilarSong(id: $0) }
    }
}

extension SubsonicSource: ServerSimilarSongDetailsConnector {
    /// 排除过服务器上某个曲库时只给 id:答复里看不出一首歌在哪个库,不能把排除掉的放进来。
    func fetchSimilarSongs(for path: String, limit: Int) async throws -> [ServerSimilarSong] {
        try await fetchSimilarChildren(for: path, limit: limit).map { child in
            let title = (child.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isSong = child.isVideo != true && child.isDir != true && !title.isEmpty
            return ServerSimilarSong(id: child.id, song: isSong && excludedLibraryIDs.isEmpty ? buildSong(from: child) : nil)
        }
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

extension RoutedSubsonicConnector: RoutedSimilarSongsForwarding, ServerSimilarSongDetailsConnector {
    func fetchSimilarSongs(for path: String, limit: Int) async throws -> [ServerSimilarSong] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerSimilarSongsConnector else { return [] }
            return try await provider.similarSongs(for: path, limit: limit)
        }
    }
}
extension RoutedMediaServerConnector: RoutedSimilarSongsForwarding {}
