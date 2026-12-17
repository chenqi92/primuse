import Foundation
import GRDB
import CryptoKit
import os

/// A temporary SQLite table keeps the membership lookup off the main thread and out of the song cache.
public struct SongloftAudiobookIndex: Sendable {
    private static let epochs = OSAllocatedUnfairLock(initialState: [String: Int]())
    private let membership: DatabaseQueue?
    public let revision: String

    public static func invalidate(sourceID: String) {
        epochs.withLock { $0[sourceID, default: 0] &+= 1 }
    }

    static func stamp(_ books: [SongloftPlaylist], sourceID: String) -> String {
        let epoch = epochs.withLock { $0[sourceID, default: 0] }
        let keys = books.filter(\.isAudiobook).sorted { $0.id < $1.id }.map {
            "\($0.id):\($0.updatedAt ?? ""):\($0.songCount):\($0.name)"
        }
        return SongloftAPIProtocol.digest("\(epoch)|" + keys.joined(separator: "\n"))
    }

    public static let empty = Self(membership: nil, revision: "")
    private init(membership: DatabaseQueue?, revision: String) {
        self.membership = membership
        self.revision = revision
    }

    static func build(books: [SongloftPlaylist], sourceID: String,
                      ids: @Sendable (Int64) async throws -> [Int64]) async throws -> Self {
        let stamp = stamp(books, sourceID: sourceID)
        let selected = books.filter(\.isAudiobook).sorted { $0.id < $1.id }
        guard !selected.isEmpty else { return Self(membership: nil, revision: stamp) }
        let db = try DatabaseQueue(path: "")
        try await db.write { database in
            try database.execute(sql: "CREATE TABLE audiobook (track INTEGER PRIMARY KEY, playlist INTEGER, name TEXT, ordinal INTEGER)")
        }
        for book in selected {
            try Task.checkCancellation()
            let members = try await ids(book.id)
            try await db.write { database in
                let insert = try database.makeStatement(sql: "INSERT OR IGNORE INTO audiobook VALUES(?, ?, ?, ?)")
                for (index, id) in members.enumerated() {
                    try Task.checkCancellation()
                    try insert.execute(arguments: [id, book.id, book.name, index + 1])
                }
            }
        }
        return Self(membership: db, revision: stamp)
    }

    func book(trackID: Int64) -> (id: Int64, name: String, ordinal: Int)? {
        guard let membership else { return nil }
        return try? membership.read { database in
            let statement = try database.cachedStatement(sql: "SELECT playlist, name, ordinal FROM audiobook WHERE track = ?")
            guard let row = try Row.fetchOne(statement, arguments: [trackID]) else { return nil }
            return (row[0], row[1], row[2])
        }
    }

    public static func bookID(_ song: Song) -> Int64? {
        guard let value = song.serverLibraryID, value.hasPrefix("songloft:book:"),
              SongloftAPIProtocol.trackID(from: song.filePath) != nil else { return nil }
        return Int64(value.dropFirst("songloft:book:".count))
    }
}

extension SongloftServiceClient {
    public func supportsPlaylistProgress() async throws -> Bool {
        struct Info: Decodable, Sendable { let version: String }
        let info: Info
        do { info = try await json(path: "/version") }
        catch SongloftServiceError.badServerResponse(404) { return false }
        let parts = info.version.drop(while: { $0 == "v" }).split(separator: ".").prefix(3).compactMap {
            Int($0.prefix(while: \.isNumber))
        }
        guard parts.count == 3 else { return false }
        return !parts.lexicographicallyPrecedes([2, 13, 10])
    }

    private func audiobookPlaylists() async throws -> [SongloftPlaylist] {
        guard try await supportsPlaylistProgress() else { return [] }
        let result = try await playlistIndex()
        guard result.unreadableCount == 0 else { throw SongloftServiceError.invalidResponse }
        return result.playlists.filter(\.isAudiobook)
    }

    public func audiobookRevisionHint() async throws -> String {
        let books = try await audiobookPlaylists()
        return SongloftAudiobookIndex.stamp(books, sourceID: sourceID)
    }

    public func audiobookIndex() async throws -> SongloftAudiobookIndex {
        let books = try await audiobookPlaylists()
        return try await SongloftAudiobookIndex.build(books: books, sourceID: sourceID) { id in
            let list = try await self.playlistSongIDList(id: id)
            guard list.unreadableCount == 0 else { throw SongloftServiceError.invalidResponse }
            return list.ids
        }
    }
}
