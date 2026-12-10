import Foundation
import PrimuseKit

/// Dual-view entry for Emby / Jellyfin favorites and playlist items: preserves
/// tolerant ID/display-track extraction while also decoding full `AudioItem`
/// metadata when present so collection-only online bridge tracks can be
/// admitted directly into the local library (`playableSongs`).
struct MediaServerCollectionAudioEntry: MediaServerPagedItem {
    let summary: MediaServerPlaylistEntry
    let audioItem: MediaServerAudioItem?

    var pagingID: String { summary.pagingID }

    init(from decoder: Decoder) throws {
        summary = try MediaServerPlaylistEntry(from: decoder)
        audioItem = try? MediaServerAudioItem(from: decoder)
    }
}

extension MediaServerSource {
    static var syntheticCollectionLibrary: Library {
        Library(id: "", name: "", collectionType: "music", childCount: nil, locations: nil)
    }

    /// Resolves candidate libraries for scanning: when a server advertises an
    /// empty `music` view alongside virtual pathless `mixed` views (typical of
    /// online-to-Emby bridge servers), include the unexcluded virtual `mixed`
    /// views once the `music` views probe empty so scans do not silently skip
    /// the only populated bridge view.
    func unexcludedVirtualMixedFallbackLibraries(
        from available: [Library],
        alreadySelected selected: [Library]
    ) -> [Library] {
        let selectedIDs = Set(selected.map(\.id))
        return available.filter { candidate in
            !selectedIDs.contains(candidate.id)
                && !excludedLibraryIDs.contains(candidate.id)
                && candidate.contentKind == .mixed
        }
    }

    func fetchCompatibleAudioCatalogProbe(
        parentID: String
    ) async throws -> (totalCount: Int, newestCreatedMarker: String) {
        guard let userID else { throw SourceError.authenticationFailed }
        let itemTypes = includeItemTypes(forParentID: parentID)
        do {
            let data = try await performRequest(
                path: "/Users/\(userID)/Items",
                queryItems: [
                    URLQueryItem(name: "ParentId", value: parentID),
                    URLQueryItem(name: "IncludeItemTypes", value: itemTypes),
                    URLQueryItem(name: "Recursive", value: "true"),
                    URLQueryItem(name: "SortBy", value: "DateCreated"),
                    URLQueryItem(name: "SortOrder", value: "Descending"),
                    URLQueryItem(name: "Fields", value: "DateCreated"),
                    URLQueryItem(name: "EnableImages", value: "false"),
                    URLQueryItem(name: "EnableUserData", value: "false"),
                    URLQueryItem(name: "StartIndex", value: "0"),
                    URLQueryItem(name: "Limit", value: "1"),
                ]
            )
            return try decodeCatalogProbeResponse(data)
        } catch is CancellationError {
            throw CancellationError()
        } catch SourceError.authenticationFailed {
            throw SourceError.authenticationFailed
        } catch {
            // Non-standard / online-bridge Emby servers may reject `SortBy=DateCreated`
            // or omit `/Items` listing on synthetic views while still serving
            // favorites, playlists, and online search.
            do {
                let fallbackData = try await performRequest(
                    path: "/Users/\(userID)/Items",
                    queryItems: [
                        URLQueryItem(name: "ParentId", value: parentID),
                        URLQueryItem(name: "IncludeItemTypes", value: itemTypes),
                        URLQueryItem(name: "Recursive", value: "true"),
                        URLQueryItem(name: "StartIndex", value: "0"),
                        URLQueryItem(name: "Limit", value: "1"),
                    ]
                )
                return try decodeCatalogProbeResponse(fallbackData)
            } catch is CancellationError {
                throw CancellationError()
            } catch SourceError.authenticationFailed {
                throw SourceError.authenticationFailed
            } catch let paged as PagedSongCatalogError {
                throw paged
            } catch let failure as HTTPResponseFailure where [400, 404, 405, 501].contains(failure.statusCode) {
                return (0, "-")
            } catch is DecodingError {
                return (0, "-")
            }
        }
    }

    private func decodeCatalogProbeResponse(
        _ data: Data
    ) throws -> (totalCount: Int, newestCreatedMarker: String) {
        let response = try decoder.decode(ItemResponse.self, from: data)
        if let total = response.totalRecordCount {
            guard total >= 0, total <= Self.maximumCatalogTracks else {
                throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
            }
            let newest = response.items.first?.dateCreated
            let marker = newest.map { String(Int64($0.timeIntervalSince1970)) } ?? "-"
            return (total, marker)
        }
        if response.items.isEmpty {
            return (0, "-")
        }
        throw PagedSongCatalogError.unavailable
    }

    func fetchCompatibleAudioItemsPage(
        parentID: String,
        startIndex: Int,
        limit: Int
    ) async throws -> ItemResponse {
        guard let userID else { throw SourceError.authenticationFailed }
        let itemTypes = includeItemTypes(forParentID: parentID)
        do {
            let data = try await performRequest(
                path: "/Users/\(userID)/Items",
                queryItems: [
                    URLQueryItem(name: "ParentId", value: parentID),
                    URLQueryItem(name: "IncludeItemTypes", value: itemTypes),
                    URLQueryItem(name: "Recursive", value: "true"),
                    URLQueryItem(name: "SortBy", value: "SortName"),
                    URLQueryItem(name: "SortOrder", value: "Ascending"),
                    URLQueryItem(name: "Fields", value: Self.catalogItemFields),
                    URLQueryItem(name: "EnableUserData", value: "true"),
                    URLQueryItem(name: "StartIndex", value: String(startIndex)),
                    URLQueryItem(name: "Limit", value: String(limit)),
                ]
            )
            return try decoder.decode(ItemResponse.self, from: data)
        } catch is CancellationError {
            throw CancellationError()
        } catch SourceError.authenticationFailed {
            throw SourceError.authenticationFailed
        } catch let failure as HTTPResponseFailure where [400, 500].contains(failure.statusCode) {
            let fallbackData = try await performRequest(
                path: "/Users/\(userID)/Items",
                queryItems: [
                    URLQueryItem(name: "ParentId", value: parentID),
                    URLQueryItem(name: "IncludeItemTypes", value: itemTypes),
                    URLQueryItem(name: "Recursive", value: "true"),
                    URLQueryItem(name: "StartIndex", value: String(startIndex)),
                    URLQueryItem(name: "Limit", value: String(limit)),
                ]
            )
            return try decoder.decode(ItemResponse.self, from: fallbackData)
        } catch let failure as HTTPResponseFailure where [404, 405, 501].contains(failure.statusCode) {
            return ItemResponse(items: [], totalRecordCount: 0)
        }
    }

    func buildPlayableSongs(
        from entries: [MediaServerCollectionAudioEntry]
    ) -> [String: Song] {
        let now = Date()
        let fallbackLibrary = Self.syntheticCollectionLibrary
        var playable: [String: Song] = [:]
        for entry in entries {
            guard let id = entry.summary.id, !id.isEmpty, playable[id] == nil,
                  let audio = entry.audioItem,
                  !Self.isNonAudioCollectionType(audio.type) else { continue }
            if kind == .emby {
                embyLyricsProbedItemIDs.insert(audio.id)
                embyLyricsStreams[audio.id] = audio.embyLyricsStream
            }
            playable[id] = buildSong(from: audio, dateAddedFallback: now, library: fallbackLibrary)
        }
        return playable
    }

    private static func isNonAudioCollectionType(_ rawType: String?) -> Bool {
        guard let normalized = rawType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return false }
        return ["video", "movie", "episode", "musicvideo", "folder", "playlist", "musicalbum", "musicartist"].contains(normalized)
    }
}

extension MediaServerAudioItem {
    var isRemoteOrBridgeStream: Bool {
        if ExternalProgressiveStreamPolicy.isRemoteStreamPath(path) {
            return true
        }
        if let mediaSources,
           mediaSources.contains(where: { source in
               source.isRemote == true
                   || (source.streamProtocol?.caseInsensitiveCompare("Http") == .orderedSame)
                   || ExternalProgressiveStreamPolicy.isRemoteStreamPath(source.path)
           }) {
            return true
        }
        return false
    }
}
