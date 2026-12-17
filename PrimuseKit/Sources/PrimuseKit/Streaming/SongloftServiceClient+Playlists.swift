import Foundation

public struct SongloftPlaylistContents: Sendable {
    public let playlist: SongloftPlaylist
    public let ids: [Int64]
}

public enum SongloftPlaylistWriteError: Error, Equatable {
    case readOnly
    case changed
    case notConfirmed
}

extension SongloftServiceClient {
    private struct OrderedIDs: Decodable, Sendable {
        let ids: [Int64]
        let total: Int
    }

    /// 列表展示可以容忍字段缺失，编辑时不能把缺失的类型当成普通歌单或把名称写成空串。
    private struct EditableDetail: Decodable, Sendable {
        let playlist: SongloftPlaylist

        private enum CodingKeys: String, CodingKey { case type, name, songCount, labels }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            _ = try fields.decode(String.self, forKey: .type)
            _ = try fields.decodeIfPresent([String].self, forKey: .labels)
            guard try fields.decode(Int.self, forKey: .songCount) >= 0,
                  try !fields.decode(String.self, forKey: .name).isEmpty else {
                throw SongloftServiceError.invalidResponse
            }
            playlist = try SongloftPlaylist(from: decoder)
        }
    }

    /// 旧版服务端重排只校验数量，写回前还需要核对完整的成员和顺序。
    public func playlistContents(id: Int64) async throws -> SongloftPlaylistContents {
        let detail = try await editablePlaylist(id: id)
        let rows: OrderedIDs = try await json(path: "/playlists/\(id)/song-ids", query: [
            URLQueryItem(name: "sort", value: "position"), URLQueryItem(name: "order", value: "asc"),
        ])
        guard rows.total == rows.ids.count, rows.total == detail.songCount,
              rows.ids.allSatisfy({ $0 > 0 }), Set(rows.ids).count == rows.total else {
            throw SongloftServiceError.invalidResponse
        }
        return SongloftPlaylistContents(playlist: detail, ids: rows.ids)
    }

    public func editablePlaylist(id: Int64) async throws -> SongloftPlaylist {
        guard id > 1 else { throw SongloftPlaylistWriteError.readOnly }
        let detail: EditableDetail = try await json(path: "/playlists/\(id)")
        let current = detail.playlist
        guard current.id == id else { throw SongloftServiceError.invalidResponse }
        guard current.type == "normal", current.labels?.contains("built_in") != true else {
            throw SongloftPlaylistWriteError.readOnly
        }
        return current
    }

    public func createPlaylist(named name: String) async throws -> SongloftPlaylist {
        let title = try Self.playlistName(name)
        let body = try JSONEncoder().encode(["name": title, "type": "normal", "request_id": UUID().uuidString])
        let (data, _) = try await data(path: "/playlists", method: "POST", body: body)
        struct Created: Decodable { let id: Int64 }
        guard let created = try? JSONDecoder().decode(Created.self, from: data) else {
            throw SongloftPlaylistWriteError.notConfirmed
        }
        let confirmed = try await editablePlaylist(id: created.id)
        guard confirmed.name == title, confirmed.songCount == 0 else { throw SongloftPlaylistWriteError.notConfirmed }
        return confirmed
    }

    /// 服务端的 PUT 会同时覆盖名称和简介。只从服务器补齐未改的字段，保留其他设备的修改。
    public func updatePlaylist(
        id: Int64, name: String? = nil, description: String? = nil, audiobook: Bool? = nil,
        expected: SongloftPlaylist? = nil
    ) async throws -> SongloftPlaylist {
        guard playlistWriteIDs.insert(id).inserted else { throw SongloftPlaylistWriteError.changed }
        defer { playlistWriteIDs.remove(id) }
        let title = try name.map(Self.playlistName)
        if audiobook != nil, !(try await supportsPlaylistProgress()) { throw SongloftPlaylistWriteError.readOnly }
        let current = try await editablePlaylist(id: id)
        guard let original = current.description else { throw SongloftServiceError.invalidResponse }
        if let expected {
            guard expected.id == id, name == nil || current.name == expected.name,
                  description == nil || original == expected.description,
                  audiobook == nil || current.isAudiobook == expected.isAudiobook else {
                throw SongloftPlaylistWriteError.changed
            }
        }
        struct Changes: Encodable {
            let name: String
            let description: String
            let audiobook: Bool?
        }
        let change = Changes(name: title ?? current.name, description: description ?? original, audiobook: audiobook)
        if current.name == change.name, original == change.description,
           audiobook == nil || current.isAudiobook == audiobook { return current }
        _ = try await data(path: "/playlists/\(id)", method: "PUT", body: JSONEncoder().encode(change))
        let confirmed = try await editablePlaylist(id: id)
        guard confirmed.name == change.name, confirmed.description == change.description,
              confirmed.isAudiobook == (audiobook ?? current.isAudiobook),
              Set(confirmed.labels ?? []).subtracting(["audiobook"]) == Set(current.labels ?? []).subtracting(["audiobook"]) else {
            throw SongloftPlaylistWriteError.notConfirmed
        }
        return confirmed
    }

    public func removeSongs(_ ids: Set<Int64>, fromPlaylist id: Int64) async throws -> SongloftPlaylistContents {
        guard playlistWriteIDs.insert(id).inserted else { throw SongloftPlaylistWriteError.changed }
        defer { playlistWriteIDs.remove(id) }
        guard !ids.isEmpty, ids.allSatisfy({ $0 > 0 }) else { throw SongloftServiceError.invalidResponse }
        let current = try await playlistContents(id: id)
        let removing = current.ids.filter(ids.contains)
        guard !removing.isEmpty else { return current }
        for song in removing {
            try Task.checkCancellation()
            _ = try await data(path: "/playlists/\(id)/songs/\(song)", method: "DELETE")
        }
        let confirmed = try await playlistContents(id: id)
        guard ids.isDisjoint(with: confirmed.ids) else { throw SongloftPlaylistWriteError.notConfirmed }
        return confirmed
    }

    public func reorderPlaylist(
        id: Int64, expected: [Int64], ordered: [Int64]
    ) async throws -> SongloftPlaylistContents {
        guard playlistWriteIDs.insert(id).inserted else { throw SongloftPlaylistWriteError.changed }
        defer { playlistWriteIDs.remove(id) }
        let current = try await playlistContents(id: id)
        guard current.ids == expected else { throw SongloftPlaylistWriteError.changed }
        guard expected.count == ordered.count, Set(expected) == Set(ordered) else {
            throw SongloftServiceError.invalidResponse
        }
        guard expected != ordered else { return current }
        _ = try await data(
            path: "/playlists/\(id)/songs/reorder", method: "PUT", body: JSONEncoder().encode(["song_ids": ordered])
        )
        let confirmed = try await playlistContents(id: id)
        guard confirmed.ids == ordered else { throw SongloftPlaylistWriteError.notConfirmed }
        return confirmed
    }

    private static func playlistName(_ value: String) throws -> String {
        let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw SongloftServiceError.invalidResponse }
        return title
    }
}
