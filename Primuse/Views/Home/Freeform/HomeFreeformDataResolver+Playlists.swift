#if os(iOS) || os(macOS)
import Foundation
import PrimuseKit
import SwiftUI

extension HomeFreeformDataResolver {
    static func playlistMix(_ entries: [HomeFreeformCuratedEntry], limit: Int,
                            library: MusicLibrary) async -> [String] {
        var mix = HomeFreeformPlaylistGroupPolicy.SongMix(limit: limit)
        for entry in HomeFreeformPlaylistGroupPolicy.sanitizedPlaylistEntries(entries) {
            guard !Task.isCancelled else { return [] }
            guard mix.nextLimit > 0 else { break }
            let ids: [String]
            switch entry.kind {
            case .playlist:
                guard visibleRegularPlaylist(id: entry.targetID, in: library) != nil,
                      let members = await library.playlistMemberIDsOffTheMain(entry.targetID) else { continue }
                ids = members
            case .smartPlaylist:
                guard let smart = visibleSmartPlaylist(id: entry.targetID, in: library) else { continue }
                ids = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: PlayHistoryStore.shared)
            default: continue
            }
            if let visible = await library.visiblePlaylistPrefix(ids, limit: mix.nextLimit) {
                mix.append(visible)
            }
        }
        return mix.ids
    }

    static func resolveCuratedGroup(
        block: HomeFreeformBlock,
        title: String,
        icon: String,
        entries: [HomeFreeformCuratedEntry],
        limit: Int,
        library: MusicLibrary
    ) async -> HomeFreeformResolvedBlock {
        var items: [HomeFreeformCardItem] = []
        var firstPlayableIDs: [String] = []
        var hasMoreVisible = false
        var visibleTotal = 0

        for entry in entries {
            if items.count >= limit {
                if await isCuratedEntryVisible(entry, library: library) {
                    hasMoreVisible = true
                    visibleTotal += 1
                }
                continue
            }
            if let item = await resolveCuratedEntry(entry, sortOrder: block.sortOrder, library: library) {
                if firstPlayableIDs.isEmpty {
                    firstPlayableIDs = await previewPlayableSongIDs(for: item.payload, library: library)
                }
                items.append(item)
                visibleTotal += 1
            }
        }

        let showMore = hasMoreVisible ? HomeFreeformSliceDestination.blockAll(block) : nil
        return HomeFreeformResolvedBlock(
            headerTitle: title,
            headerSubtitle: block.subtitle,
            iconName: icon,
            tintHex: block.tintHex,
            items: items,
            playableSongIDs: firstPlayableIDs,
            totalCount: visibleTotal,
            builtinDestination: nil,
            viewAllSlice: showMore
        )
    }

    static func resolveCuratedEntry(
        _ entry: HomeFreeformCuratedEntry,
        sortOrder: HomeFreeformSortOrder,
        library: MusicLibrary
    ) async -> HomeFreeformCardItem? {
        switch entry.kind {
        case .presetRule, .customRule:
            let group = entry.ruleGroup
                ?? HomeFreeformPreset(rawValue: entry.targetID)?.ruleGroup
                ?? SmartPlaylistRuleGroup(rules: [], combinator: .and)
            let isLarge = (LibraryCountsModel.musicSongCount(in: library) ?? 0) > 50_000
            let sampleCap = isLarge ? 64 : maxPlayableQueueIDs
            let match = await evaluateRuleMatch(
                id: "freeform.entry.\(entry.id)", title: entry.title, group: group,
                sortOrder: sortOrder, limit: sampleCap, includeExactTotal: !isLarge, library: library
            )
            let covers = await representativeCoverSongs(from: match.songIDs, limit: 4, library: library)
            let slice = HomeFreeformSliceDestination.ruleSlice(
                title: entry.title, group: group, sortOrder: sortOrder, granularity: .songs, tintHex: entry.tintHex
            )
            let exactKnown = !isLarge || match.totalCount < sampleCap
            let countText = exactKnown ? LibraryCountText.songs(match.totalCount) : ""
            return HomeFreeformCardItem(
                id: entry.id, title: entry.title, subtitle: entry.subtitle ?? countText,
                badge: exactKnown ? countText : nil,
                tintHex: entry.tintHex, symbolName: entry.symbolName ?? entry.kind.icon, coverSongs: covers,
                payload: .slice(slice, songIDs: Array(match.songIDs.prefix(maxPlayableQueueIDs)))
            )

        case .genre:
            let slice = HomeFreeformSliceDestination.genreSlice(
                genreID: entry.targetID, genreName: entry.title, sortOrder: sortOrder, granularity: .songs
            )
            var ids: [String] = []
            var total = 0
            if let reader = PlaybackCatalogAccess.reader(for: library),
               let fetched = try? await reader.read({ catalog -> ([String], Int) in
                   let rows = try catalog.genreSongRowList(genreID: entry.targetID).rowids
                   return (try catalog.songs(rowids: Array(rows.prefix(maxPlayableQueueIDs))).map(\.id), rows.count)
               }) {
                ids = fetched.0
                total = fetched.1
            }
            let covers = await representativeCoverSongs(from: ids, limit: 4, library: library)
            let countText = LibraryCountText.songs(total)
            return HomeFreeformCardItem(
                id: entry.id, title: entry.title, subtitle: countText, badge: countText,
                tintHex: entry.tintHex, symbolName: entry.symbolName ?? "guitars", coverSongs: covers,
                payload: .slice(slice, songIDs: ids)
            )

        case .language, .mood, .decade:
            let field: HomeFreeformTagField = switch entry.kind {
            case .language: .language
            case .mood: .mood
            default: .decade
            }
            let group = ruleGroup(for: field, value: entry.targetID)
            let isLarge = (LibraryCountsModel.musicSongCount(in: library) ?? 0) > 50_000
            let sampleCap = isLarge ? 64 : maxPlayableQueueIDs
            let match = await evaluateRuleMatch(
                id: "freeform.tag.\(entry.id)", title: entry.title, group: group,
                sortOrder: sortOrder, limit: sampleCap, includeExactTotal: !isLarge, library: library
            )
            let covers = await representativeCoverSongs(from: match.songIDs, limit: 4, library: library)
            let slice = HomeFreeformSliceDestination.ruleSlice(
                title: entry.title, group: group, sortOrder: sortOrder, granularity: .songs, tintHex: entry.tintHex
            )
            let exactKnown = !isLarge || match.totalCount < sampleCap
            let countText = exactKnown ? LibraryCountText.songs(match.totalCount) : ""
            return HomeFreeformCardItem(
                id: entry.id, title: entry.title, subtitle: countText, badge: exactKnown ? countText : nil,
                tintHex: entry.tintHex, symbolName: entry.symbolName ?? field.icon, coverSongs: covers,
                payload: .slice(slice, songIDs: Array(match.songIDs.prefix(maxPlayableQueueIDs)))
            )

        case .playlist:
            guard let playlist = visibleRegularPlaylist(id: entry.targetID, in: library) else {
                return nil
            }
            let playlistEntry = HomePlaylistEntry.playlist(playlist)
            let songCount = library.playlistCountForDisplay(playlist.id)
            let countText = LibraryCountText.songs(songCount)
            return HomeFreeformCardItem(
                id: entry.id,
                title: playlistEntry.displayName,
                subtitle: entry.subtitle ?? countText,
                badge: countText,
                tintHex: entry.tintHex,
                symbolName: entry.symbolName ?? "music.note.list",
                coverSongs: [],
                payload: .playlist(playlist, songCount: songCount)
            )

        case .smartPlaylist:
            guard let smart = visibleSmartPlaylist(id: entry.targetID, in: library) else {
                return nil
            }
            let summary = HomePlaylistEntry.smartSummary(smart)
            let defaultSymbol = smart.effectiveKind == .ai ? "sparkles" : "slider.horizontal.3"
            return HomeFreeformCardItem(
                id: entry.id,
                title: smart.name,
                subtitle: entry.subtitle ?? summary,
                badge: summary,
                tintHex: entry.tintHex,
                symbolName: entry.symbolName ?? defaultSymbol,
                coverSongs: [],
                payload: .smartPlaylist(smart, songCount: smart.aiConfiguration?.selections.count ?? 0)
            )

        case .folder:
            let slice = HomeFreeformSliceDestination.folderSlice(
                encodedFolderID: entry.targetID, folderTitle: entry.title, sortOrder: sortOrder, granularity: .songs
            )
            var ids: [String] = []
            if let nodeID = HomeFolderPinStorage.decode(entry.targetID).first {
                var rules = [SmartPlaylistRule(field: .sourceID, op: .equals, value: nodeID.sourceID)]
                if !nodeID.normalizedRelativePath.isEmpty {
                    rules.append(SmartPlaylistRule(field: .directory, op: .contains, value: nodeID.normalizedRelativePath))
                }
                let group = SmartPlaylistRuleGroup(rules: rules, combinator: .and)
                ids = await evaluateSongIDs(
                    id: "freeform.folder.\(entry.id)", title: entry.title, group: group,
                    sortOrder: sortOrder, library: library
                )
            }
            let covers = await representativeCoverSongs(from: ids, limit: 4, library: library)
            let countText = LibraryCountText.songs(ids.count)
            return HomeFreeformCardItem(
                id: entry.id, title: entry.title, subtitle: countText, badge: countText,
                tintHex: entry.tintHex, symbolName: "folder.fill", coverSongs: covers,
                payload: .slice(slice, songIDs: Array(ids.prefix(maxPlayableQueueIDs)))
            )

        case .artist:
            guard let artist = await fetchArtist(id: entry.targetID, library: library) else { return nil }
            let countText = LibraryCountText.songs(artist.songCount)
            return HomeFreeformCardItem(
                id: entry.id, title: artist.name, subtitle: countText, badge: countText,
                tintHex: entry.tintHex, symbolName: "music.mic", coverSongs: [],
                payload: .artist(artist)
            )

        case .album:
            guard let album = await fetchAlbum(id: entry.targetID, library: library) else { return nil }
            return albumCard(album, artworkSong: nil, tintHex: entry.tintHex)
        }
    }

    static func visibleRegularPlaylist(id: String, in library: MusicLibrary) -> Playlist? {
        guard !id.isEmpty else { return nil }
        let hidden = PlaylistHiddenState.shared
        guard !hidden.isHidden(PlaylistGrouping.reference(id: id, smart: false)) else { return nil }
        if id == MusicLibrary.likedSongsPlaylistID {
            return library.playlist(id: id)
                ?? Playlist(id: MusicLibrary.likedSongsPlaylistID, name: String(localized: "sidebar_liked_songs"))
        }
        return library.playlistsForDisplay.first { $0.id == id }
    }

    static func visibleSmartPlaylist(id: String, in library: MusicLibrary) -> SmartPlaylist? {
        guard !id.isEmpty else { return nil }
        let hidden = PlaylistHiddenState.shared
        guard !hidden.isHidden(PlaylistGrouping.reference(id: id, smart: true)) else { return nil }
        return library.smartPlaylists.first { !$0.isDeleted && $0.id == id }
    }

    private static func isCuratedEntryVisible(
        _ entry: HomeFreeformCuratedEntry,
        library: MusicLibrary
    ) async -> Bool {
        switch entry.kind {
        case .playlist:
            return visibleRegularPlaylist(id: entry.targetID, in: library) != nil
        case .smartPlaylist:
            return visibleSmartPlaylist(id: entry.targetID, in: library) != nil
        case .artist:
            return await fetchArtist(id: entry.targetID, library: library) != nil
        case .album:
            return await fetchAlbum(id: entry.targetID, library: library) != nil
        case .presetRule, .customRule, .genre, .language, .mood, .decade, .folder:
            return true
        }
    }

    private static func previewPlayableSongIDs(
        for payload: HomeFreeformCardItem.Payload,
        library: MusicLibrary
    ) async -> [String] {
        switch payload {
        case .slice(_, let ids):
            return ids
        case .playlist(let playlist, _):
            let removed = library.locallyRemovedMirrorSongs(in: playlist.id)
            return Array(library.songIDs(forPlaylist: playlist.id).filter { !removed.contains($0) }.prefix(maxPlayableQueueIDs))
        case .smartPlaylist(let smart, _):
            let ids = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: PlayHistoryStore.shared)
            return Array(ids.prefix(maxPlayableQueueIDs))
        default:
            return []
        }
    }
}
#endif
