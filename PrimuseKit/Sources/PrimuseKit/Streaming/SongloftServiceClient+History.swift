import Foundation

/// Songloft 每个歌单只保留最近 50 首不同歌曲，重播会更新同一行的次数和时间。
public struct SongloftHistoryEntry: Sendable, Decodable {
    public let song: SongloftTrack
    public let playCount: Int
    public let playedAt: Date

    private enum CodingKeys: String, CodingKey { case song, playCount, playedAt }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        song = try fields.decode(SongloftTrack.self, forKey: .song)
        playCount = try fields.decode(Int.self, forKey: .playCount)
        let timestamp = try fields.decode(String.self, forKey: .playedAt)
        guard song.id > 0, playCount > 0, playCount <= Int32.max,
              let date = SongloftAPIProtocol.date(timestamp) else { throw SongloftServiceError.invalidResponse }
        playedAt = date
    }
}

extension SongloftServiceClient {
    func reportPlayback(trackID: Int64, submission: Bool, playlistID: Int64?) async throws {
        guard trackID > 0 else { throw SongloftServiceError.invalidResponse }
        var query = [
            URLQueryItem(name: "type", value: submission ? "finish" : "play"),
            URLQueryItem(name: "source", value: "primuse"),
        ]
        // finish 可能是旧歌曲的补报，此时正在播放的歌单已经变了。
        if !submission, let playlistID, playlistID > 0 {
            query.append(URLQueryItem(name: "context_type", value: "playlist"))
            query.append(URLQueryItem(name: "context_key", value: String(playlistID)))
        }
        _ = try await data(path: "/songs/\(trackID)/played", method: "POST", query: query)
    }

    public func playlistHistory(id: Int64) async throws -> [SongloftHistoryEntry] {
        guard id > 0 else { throw SongloftServiceError.invalidResponse }
        struct History: Decodable {
            let items: [SongloftHistoryEntry]
            let total: Int
        }
        let result: History = try await json(path: "/play-history", query: [
            URLQueryItem(name: "context_type", value: "playlist"),
            URLQueryItem(name: "context_key", value: String(id)),
            URLQueryItem(name: "limit", value: "50"),
        ])
        guard result.total == result.items.count, result.total <= 50,
              Set(result.items.map { $0.song.id }).count == result.total else {
            throw SongloftServiceError.invalidResponse
        }
        return result.items
    }

    /// 一次 play 只属于一个上下文。歌单之间次数可以相加，末次播放时间不能当作每次播放的日期。
    public func listeningStats() async throws -> ServerListeningStatsPayload {
        guard let baseURL else { throw SongloftServiceError.invalidURL }
        let index = try await playlistIndex()
        guard index.unreadableCount == 0 else { throw SongloftServiceError.invalidResponse }
        var tracks: [ServerListeningTrackAggregate] = []
        try await withThrowingTaskGroup(of: [SongloftHistoryEntry].self) { group in
            var next = index.playlists.lazy.filter {
                $0.type == "normal" && !$0.isAudiobook
            }.makeIterator()
            for _ in 0..<4 {
                guard let playlist = next.next() else { break }
                group.addTask { try await self.playlistHistory(id: playlist.id) }
            }
            while let items = try await group.next() {
                try Task.checkCancellation()
                if let playlist = next.next() {
                    group.addTask { try await self.playlistHistory(id: playlist.id) }
                }
                for item in items {
                    guard let song = item.song.makeSong(sourceID: sourceID) else { continue }
                    tracks.append(ServerListeningTrackAggregate(
                        remoteTrackID: String(item.song.id), title: song.title,
                        artist: song.artistName, album: song.albumTitle,
                        playCount: item.playCount, lastPlayedAt: item.playedAt,
                        content: ServerListeningContent(
                            songID: song.id, filePath: song.filePath, genre: song.genre,
                            serverLibraryID: song.serverLibraryID
                        )
                    ))
                }
            }
        }
        try Task.checkCancellation()
        Self.combineHistory(&tracks)
        return ServerListeningStatsPayload(
            accountFingerprint: ServerListeningStatsFingerprint.account(
                service: MusicSourceType.songloft.rawValue, endpoint: baseURL.absoluteString, accountIdentifier: username
            ),
            temporalDetail: .aggregate, tracks: tracks
        )
    }

    /// 原地压缩同一首歌在不同歌单里的记录，只保留最近一次的元数据。
    private static func combineHistory(_ tracks: inout [ServerListeningTrackAggregate]) {
        tracks.sort { lhs, rhs in
            if lhs.remoteTrackID != rhs.remoteTrackID { return lhs.remoteTrackID < rhs.remoteTrackID }
            return (lhs.lastPlayedAt ?? .distantPast) > (rhs.lastPlayedAt ?? .distantPast)
        }
        var written = 0
        var start = 0
        while start < tracks.count {
            let item = tracks[start]
            var count = item.playCount
            start += 1
            while start < tracks.count, tracks[start].remoteTrackID == item.remoteTrackID {
                count += tracks[start].playCount
                start += 1
            }
            tracks[written] = ServerListeningTrackAggregate(
                remoteTrackID: item.remoteTrackID, title: item.title, artist: item.artist, album: item.album,
                playCount: count, lastPlayedAt: item.lastPlayedAt, content: item.content
            )
            written += 1
        }
        tracks.removeLast(tracks.count - written)
    }
}
