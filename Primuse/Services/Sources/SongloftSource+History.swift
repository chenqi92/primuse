import Foundation
import PrimuseKit

extension SongloftSource: ServerListeningStatsConnector {
    func fetchServerListeningStats() async throws -> ServerListeningStatsPayload {
        try await connect()
        return try await client.listeningStats()
    }
}

#if !os(tvOS)
struct SongloftPlaylistHistoryRow: Identifiable, Sendable {
    let id: Int64
    let title: String
    let artist: String?
    let playedAt: Date
    let playCount: Int
    let memberSongID: String?
}

protocol SongloftPlaylistHistoryConnector: MusicSourceConnector {
    func playlistHistory(id: Int64) async throws -> [SongloftPlaylistHistoryRow]
}

extension SongloftSource: SongloftPlaylistHistoryConnector {
    func playlistHistory(id: Int64) async throws -> [SongloftPlaylistHistoryRow] {
        try await connect()
        let entries = try await client.playlistHistory(id: id)
        guard !entries.isEmpty else { return [] }
        // 移出歌单后服务端仍保留历史。只让仍在歌单内的歌曲从这里起播。
        var missing = Set(entries.map { $0.song.id })
        for trackID in try await client.playlistSongIDs(id: id) {
            missing.remove(trackID)
            if missing.isEmpty { break }
        }
        return entries.map { entry in
            let song = entry.song.makeSong(sourceID: sourceID)
            return SongloftPlaylistHistoryRow(
                id: entry.song.id, title: song?.title ?? entry.song.title ?? String(localized: "unknown_title"),
                artist: song?.artistName ?? entry.song.artist, playedAt: entry.playedAt, playCount: entry.playCount,
                memberSongID: missing.contains(entry.song.id) ? nil : song?.id
            )
        }
    }
}

extension RoutedSongloftConnector: ServerListeningStatsConnector, SongloftPlaylistHistoryConnector {
    func fetchServerListeningStats() async throws -> ServerListeningStatsPayload {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerListeningStatsConnector else {
                throw ServerListeningStatsConnectorError.invalidSnapshot
            }
            return try await provider.fetchServerListeningStats()
        }
    }

    func playlistHistory(id: Int64) async throws -> [SongloftPlaylistHistoryRow] {
        try await routing.withRead { connector in
            guard let provider = connector as? any SongloftPlaylistHistoryConnector else {
                throw SongloftServiceError.invalidResponse
            }
            return try await provider.playlistHistory(id: id)
        }
    }
}
#endif
