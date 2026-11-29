import Foundation
import PrimuseKit

extension LibraryCatalogReader {
    /// Siri 按名字、按 id 找歌的候选(见 `SiriMediaSearchResolver.candidateSongs`):在主线程外
    /// 按库内顺序流式挑出,只物化可能命中的那些。
    func siriCandidateSongs(
        query: SiriMediaSearchQuery,
        resolvedItemIDs: [String],
        scope: LibrarySongScope
    ) async throws -> [Song] {
        try await read { catalog in
            try SiriMediaSearchResolver.candidateSongs(query: query, resolvedItemIDs: resolvedItemIDs) { body in
                try catalog.forEachSong(scope) { _, song in
                    try body(song)
                    return true
                }
            }
        }
    }
}

/// Siri 解析要的歌。在曲库目录上流式只取候选。
@MainActor
enum SiriLibrarySongs {
    enum Scope {
        case music
        case visible
        case spokenWord
    }

    static func candidates(
        for query: SiriMediaSearchQuery,
        identifiers: [String] = [],
        in scope: Scope,
        library: MusicLibrary
    ) async -> [Song] {
        guard let host = library.catalogHost, host.revisions.isReadable else { return [] }
        let catalogScope: LibrarySongScope
        switch scope {
        case .music: catalogScope = .visibleMusic
        case .visible: catalogScope = .visible
        case .spokenWord: catalogScope = LibrarySongScope(kinds: [.spokenWord])
        }
        do {
            return try await host.reader.siriCandidateSongs(
                query: query, resolvedItemIDs: identifiers, scope: catalogScope
            )
        } catch {
            plog("🎙️ Siri catalog candidates failed: \(error)")
            return []
        }
    }
}

/// Siri 按名字找专辑、艺人、流派时比对的名字清单(iPhone 与电视共用),在曲库目录上分批构建。
@MainActor
enum SiriLibraryNamedItems {
    static func albums(artistName: String?, library: MusicLibrary) async -> [SiriNamedMediaItem] {
        let requestedArtist = artistName?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = library.catalogHost, host.revisions.isReadable else { return [] }
        do {
            return try await host.reader.read { catalog in
                let keys = try catalog.albumKeys(visibleOnly: true).keys
                var items: [SiriNamedMediaItem] = []
                var start = 0
                while start < keys.count {
                    let end = min(keys.count, start + LibraryScale.maxMaterializedRows)
                    for album in try catalog.albums(keys: keys[start..<end], visibleCounts: true) {
                        if let item = albumItem(album, requestedArtist: requestedArtist) { items.append(item) }
                    }
                    start = end
                }
                return items
            }
        } catch {
            plog("🎙️ Siri album names catalog read failed: \(error)")
            return []
        }
    }

    static func artists(library: MusicLibrary) async -> [SiriNamedMediaItem] {
        guard let host = library.catalogHost, host.revisions.isReadable else { return [] }
        do {
            return try await host.reader.read { catalog in
                let keys = try catalog.artistKeys(visibleOnly: true).keys
                var items: [SiriNamedMediaItem] = []
                var start = 0
                while start < keys.count {
                    let end = min(keys.count, start + LibraryScale.maxMaterializedRows)
                    for artist in try catalog.artists(keys: keys[start..<end], visibleCounts: true) {
                        items.append(SiriNamedMediaItem(id: artist.id, name: artist.name))
                    }
                    start = end
                }
                return items
            }
        } catch {
            plog("🎙️ Siri artist names catalog read failed: \(error)")
            return []
        }
    }

    static func genres(library: MusicLibrary) async -> [SiriNamedMediaItem] {
        guard let host = library.catalogHost, host.revisions.isReadable else { return [] }
        do {
            return try await host.reader.read { catalog in
                var collector = GenreCollector()
                try catalog.forEachSong(.visible) { _, song in
                    collector.add(song)
                    return true
                }
                return collector.items
            }
        } catch {
            plog("🎙️ Siri genre names catalog read failed: \(error)")
            return []
        }
    }

    nonisolated private static func albumItem(_ album: Album, requestedArtist: String?) -> SiriNamedMediaItem? {
        if let requestedArtist, !requestedArtist.isEmpty,
           album.artistName?.localizedCaseInsensitiveContains(requestedArtist) != true {
            return nil
        }
        let displayName: String
        if let artist = album.artistName, !artist.isEmpty {
            displayName = "\(album.title) — \(artist)"
        } else {
            displayName = album.title
        }
        return SiriNamedMediaItem(id: album.id, name: displayName, aliases: [album.title])
    }

    private struct GenreCollector {
        private var seenRaw = Set<String>()
        private var seen = Set<String>()
        private var collected: [SiriNamedMediaItem] = []

        mutating func add(_ song: Song) {
            guard let raw = song.genre,
                  seenRaw.insert(GenreSlashConvention.applies(to: song.fileFormat) ? "\u{1}" + raw : raw).inserted
            else { return }
            for genre in GenreTagValues.browseNames(for: song) where seen.insert(genre.lowercased()).inserted {
                collected.append(SiriNamedMediaItem(id: genre, name: genre))
            }
        }

        var items: [SiriNamedMediaItem] {
            collected.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }
}
