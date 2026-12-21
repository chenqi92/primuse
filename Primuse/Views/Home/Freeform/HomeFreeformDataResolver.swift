#if os(iOS) || os(macOS)
import Foundation
import PrimuseKit
import SwiftUI

@MainActor
enum HomeFreeformDataResolver {
    nonisolated static let maxPlayableQueueIDs = 300
    nonisolated static let maxMaterializedSongs = 64

    nonisolated static func defaultTitle(for block: HomeFreeformBlock) -> String {
        if !block.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return block.title }
        switch block.source {
        case .customRule(_, _, let presetID):
            if let presetID, let preset = HomeFreeformPreset(rawValue: presetID) { return HomeFreeformText.presetTitle(preset) }
            return HomeFreeformText.string("home_freeform_default_custom_rule_title")
        case .genre(_, let genreName, _): return genreName
        case .tagValue(let field, let value, _): return field == .decade ? "\(value)s" : value
        case .playlist(_, let name): return name
        case .smartPlaylist(_, let name, _): return name
        case .folder(_, let title, _): return title
        case .artist(_, let name, _): return name
        case .curatedGroup: return HomeFreeformText.string("home_freeform_default_curated_title")
        case .dynamicFeed(let feed): return HomeFreeformText.string(feed.titleKey)
        case .classicWidget(let widget): return HomeFreeformText.string(widget.titleKey)
        }
    }

    nonisolated static func defaultIcon(for block: HomeFreeformBlock) -> String {
        if let icon = block.iconName, !icon.isEmpty { return icon }
        switch block.source {
        case .customRule(_, _, let presetID):
            if let presetID, let preset = HomeFreeformPreset(rawValue: presetID) { return preset.icon }
            return "sparkles.rectangle.stack"
        case .genre: return "guitars"
        case .tagValue(let field, _, _): return field.icon
        case .playlist: return "music.note.list"
        case .smartPlaylist: return "gearshape.2"
        case .folder: return "folder.fill"
        case .artist: return "music.mic"
        case .curatedGroup: return "square.grid.2x2.fill"
        case .dynamicFeed(let feed): return feed.icon
        case .classicWidget(let widget): return widget.icon
        }
    }

    static func resolve(
        block: HomeFreeformBlock,
        library: MusicLibrary,
        snapshot: HomeFreeformSnapshotContext,
        books: SpokenWordLibrarySnapshot?,
        radioStore: RadioStationsStore
    ) async -> HomeFreeformResolvedBlock {
        let title = defaultTitle(for: block)
        let icon = defaultIcon(for: block)
        let limit = max(1, block.itemLimit)

        switch block.source {
        case .classicWidget:
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: [], playableSongIDs: [], totalCount: 0, builtinDestination: nil, viewAllSlice: nil
            )

        case .customRule(let group, let granularity, let presetID):
            let tint = block.tintHex ?? presetID.flatMap(HomeFreeformPreset.init(rawValue:))?.tintHex
            let slice = HomeFreeformSliceDestination.ruleSlice(
                title: title, group: group, sortOrder: block.sortOrder, granularity: granularity, tintHex: tint
            )
            return await resolveRuleGroup(
                blockID: block.id, title: title, subtitle: block.subtitle, icon: icon, tintHex: tint,
                group: group, granularity: granularity, sortOrder: block.sortOrder, limit: limit,
                sliceDestination: slice, library: library
            )

        case .tagValue(let field, let value, let granularity):
            let group = ruleGroup(for: field, value: value)
            let slice = HomeFreeformSliceDestination.ruleSlice(
                title: title, group: group, sortOrder: block.sortOrder, granularity: granularity, tintHex: block.tintHex
            )
            return await resolveRuleGroup(
                blockID: block.id, title: title, subtitle: block.subtitle, icon: icon, tintHex: block.tintHex,
                group: group, granularity: granularity, sortOrder: block.sortOrder, limit: limit,
                sliceDestination: slice, library: library
            )

        case .genre(let genreID, let genreName, let granularity):
            let slice = HomeFreeformSliceDestination.genreSlice(
                genreID: genreID, genreName: genreName, sortOrder: block.sortOrder, granularity: granularity
            )
            return await resolveGenre(
                blockID: block.id, title: title, subtitle: block.subtitle, icon: icon, tintHex: block.tintHex,
                genreID: genreID, genreName: genreName, granularity: granularity, sortOrder: block.sortOrder,
                limit: limit, sliceDestination: slice, library: library
            )

        case .playlist(let playlistID, let playlistName):
            return await resolvePlaylist(
                title: title.isEmpty ? playlistName : title, subtitle: block.subtitle, icon: icon,
                tintHex: block.tintHex, playlistID: playlistID, limit: limit, library: library
            )

        case .smartPlaylist(let smartID, let smartName, let granularity):
            return await resolveSmartPlaylist(
                title: title.isEmpty ? smartName : title, subtitle: block.subtitle, icon: icon,
                tintHex: block.tintHex, smartID: smartID, granularity: granularity, limit: limit, library: library
            )

        case .folder(let encodedID, let folderTitle, let granularity):
            let slice = HomeFreeformSliceDestination.folderSlice(
                encodedFolderID: encodedID, folderTitle: folderTitle, sortOrder: block.sortOrder, granularity: granularity
            )
            return await resolveFolder(
                blockID: block.id, title: title.isEmpty ? folderTitle : title, subtitle: block.subtitle,
                icon: icon, tintHex: block.tintHex, encodedFolderID: encodedID, granularity: granularity,
                sortOrder: block.sortOrder, limit: limit, sliceDestination: slice, library: library
            )

        case .artist(let artistID, let artistName, let granularity):
            let slice = HomeFreeformSliceDestination.artistSlice(
                artistID: artistID, artistName: artistName, sortOrder: block.sortOrder, granularity: granularity
            )
            return await resolveArtist(
                title: title.isEmpty ? artistName : title, subtitle: block.subtitle, icon: icon,
                tintHex: block.tintHex, artistID: artistID, artistName: artistName, granularity: granularity,
                sortOrder: block.sortOrder, limit: limit, sliceDestination: slice, library: library
            )

        case .curatedGroup(let entries):
            return await resolveCuratedGroup(
                block: block, title: title, icon: icon, entries: entries, limit: limit, library: library
            )

        case .dynamicFeed(let feed):
            return await resolveDynamicFeed(
                block: block, feed: feed, title: title, icon: icon, limit: limit,
                library: library, snapshot: snapshot, books: books, radioStore: radioStore
            )
        }
    }

    static func ruleGroup(for field: HomeFreeformTagField, value: String) -> SmartPlaylistRuleGroup {
        switch field {
        case .language:
            return SmartPlaylistRuleGroup(rules: [
                SmartPlaylistRule(field: .language, op: .contains, value: value),
                SmartPlaylistRule(field: .genre, op: .contains, value: value),
            ], combinator: .or)
        case .mood:
            return SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .mood, op: .contains, value: value)], combinator: .and)
        case .decade:
            let base = Int(value) ?? 2000
            return SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .year, op: .between, value: "\(base)|\(base + 9)")], combinator: .and)
        }
    }

    private struct RuleMatchCacheKey: Hashable {
        let libraryID: ObjectIdentifier, searchRevision: Int, rules: [SmartPlaylistRule]
        let combinator: SmartPlaylistCombinator, sortOrder: HomeFreeformSortOrder, exactTotal: Bool
    }

    private static var ruleMatchCache: [RuleMatchCacheKey: LibraryFreeformRuleMatch] = [:]
    private static var ruleMatchCacheOrder: [RuleMatchCacheKey] = []
    private static var auxPresenceCache: [ObjectIdentifier: (revision: Int, hasLanguage: Bool, hasMood: Bool)] = [:]

    static func evaluateRuleMatch(
        id: String, title: String, group: SmartPlaylistRuleGroup, sortOrder: HomeFreeformSortOrder,
        limit: Int = maxPlayableQueueIDs, includeExactTotal: Bool = true, library: MusicLibrary
    ) async -> LibraryFreeformRuleMatch {
        let cap = min(max(1, limit), 500)
        let libID = ObjectIdentifier(library)
        let rev = library.searchRevision
        let cacheable = sortOrder != .random && group.subgroups.isEmpty && !group.isExcluded
        let exactKey = RuleMatchCacheKey(
            libraryID: libID, searchRevision: rev, rules: group.rules,
            combinator: group.combinator, sortOrder: sortOrder, exactTotal: true
        )
        if cacheable, let cached = ruleMatchCache[exactKey], cached.songIDs.count >= min(cap, cached.totalCount) {
            return LibraryFreeformRuleMatch(songIDs: Array(cached.songIDs.prefix(cap)), totalCount: cached.totalCount)
        }
        let cacheKey = RuleMatchCacheKey(
            libraryID: libID, searchRevision: rev, rules: group.rules,
            combinator: group.combinator, sortOrder: sortOrder, exactTotal: includeExactTotal
        )
        if !includeExactTotal, cacheable, let cached = ruleMatchCache[cacheKey], cached.songIDs.count >= cap {
            return LibraryFreeformRuleMatch(songIDs: Array(cached.songIDs.prefix(cap)), totalCount: cached.totalCount)
        }
        let queryCap = (cacheable && includeExactTotal) ? max(cap, maxPlayableQueueIDs) : cap
        if let reader = PlaybackCatalogAccess.reader(for: library) {
            let needsAuxProbe = group.rules.contains { $0.field == .language || $0.field == .mood }
            var knownAux: (hasLanguage: Bool, hasMood: Bool)? = nil
            if needsAuxProbe {
                if let hit = auxPresenceCache[libID], hit.revision == rev {
                    knownAux = (hit.hasLanguage, hit.hasMood)
                } else if let probed = try? await reader.read({ try $0.freeformHasAuxiliaryTags() }) {
                    if auxPresenceCache.count >= 8 { auxPresenceCache.removeAll() }
                    auxPresenceCache[libID] = (rev, probed.hasLanguage, probed.hasMood)
                    knownAux = probed
                }
            }
            let resolvedAux = knownAux
            if let fast = try? await reader.read({ catalog in
                try catalog.matchFreeformRuleGroup(
                    group, sortOrder: sortOrder, limit: queryCap,
                    includeExactTotal: includeExactTotal, knownAuxPresence: resolvedAux
                )
            }) {
                if cacheable {
                    if ruleMatchCache[cacheKey] == nil {
                        if ruleMatchCacheOrder.count >= 32, let oldest = ruleMatchCacheOrder.first {
                            ruleMatchCacheOrder.removeFirst()
                            ruleMatchCache.removeValue(forKey: oldest)
                        }
                        ruleMatchCacheOrder.append(cacheKey)
                    }
                    ruleMatchCache[cacheKey] = fast
                }
                return LibraryFreeformRuleMatch(songIDs: Array(fast.songIDs.prefix(cap)), totalCount: fast.totalCount)
            }
        }
        let ephemeral = SmartPlaylist(
            id: id,
            name: title,
            ruleGroups: [group],
            limit: cap,
            sortField: sortOrder.smartPlaylistSortField,
            sortDirection: sortOrder.smartPlaylistSortDirection
        )
        let matched = await SmartPlaylistEngine.matchedSongIDs(
            ephemeral, in: library, history: PlayHistoryStore.shared
        )
        guard sortOrder == .releaseYear, !matched.isEmpty else {
            return LibraryFreeformRuleMatch(songIDs: Array(matched.prefix(cap)), totalCount: matched.count)
        }
        let sample = await materializeSongs(ids: Array(matched.prefix(cap)), library: library)
        let yearByID = Dictionary(uniqueKeysWithValues: sample.map { ($0.id, $0.year ?? 0) })
        let sorted = Array(matched.prefix(cap)).sorted {
            (yearByID[$0] ?? 0) > (yearByID[$1] ?? 0)
        }
        return LibraryFreeformRuleMatch(songIDs: sorted, totalCount: matched.count)
    }

    static func evaluateSongIDs(
        id: String,
        title: String,
        group: SmartPlaylistRuleGroup,
        sortOrder: HomeFreeformSortOrder,
        library: MusicLibrary
    ) async -> [String] {
        await evaluateRuleMatch(
            id: id, title: title, group: group, sortOrder: sortOrder, library: library
        ).songIDs
    }

    private static func resolveRuleGroup(
        blockID: String, title: String, subtitle: String, icon: String, tintHex: String?,
        group: SmartPlaylistRuleGroup, granularity: HomeFreeformContentGranularity,
        sortOrder: HomeFreeformSortOrder, limit: Int,
        sliceDestination: HomeFreeformSliceDestination, library: MusicLibrary
    ) async -> HomeFreeformResolvedBlock {
        let needsTotal = (granularity == .summaryCard)
        let fetchCap = granularity == .summaryCard
            ? maxPlayableQueueIDs
            : min(max(limit * 5, 64), maxPlayableQueueIDs)
        let match = await evaluateRuleMatch(
            id: "freeform.rule.\(blockID)", title: title, group: group,
            sortOrder: sortOrder, limit: fetchCap, includeExactTotal: needsTotal, library: library
        )
        return await buildBlockFromSongIDs(
            match.songIDs, explicitTotal: match.totalCount, title: title, subtitle: subtitle, icon: icon, tintHex: tintHex,
            granularity: granularity, limit: limit, sliceDestination: sliceDestination, library: library
        )
    }

    private static func resolveGenre(
        blockID: String, title: String, subtitle: String, icon: String, tintHex: String?,
        genreID: String, genreName: String, granularity: HomeFreeformContentGranularity,
        sortOrder: HomeFreeformSortOrder, limit: Int,
        sliceDestination: HomeFreeformSliceDestination, library: MusicLibrary
    ) async -> HomeFreeformResolvedBlock {
        if (sortOrder == .recentlyAdded || sortOrder == .title),
           let reader = PlaybackCatalogAccess.reader(for: library),
           let result = try? await reader.read({ catalog -> (ids: [String], total: Int) in
               let rows = try catalog.genreSongRowList(genreID: genreID).rowids
               let capped = Array(rows.prefix(maxPlayableQueueIDs))
               return (try catalog.songs(rowids: capped).map(\.id), rows.count)
           }), !result.ids.isEmpty {
            return await buildBlockFromSongIDs(
                result.ids, explicitTotal: result.total, title: title, subtitle: subtitle, icon: icon,
                tintHex: tintHex, granularity: granularity, limit: limit, sliceDestination: sliceDestination,
                library: library
            )
        }
        let group = SmartPlaylistRuleGroup(
            rules: [SmartPlaylistRule(field: .genre, op: .contains, value: genreName)],
            combinator: .and
        )
        return await resolveRuleGroup(
            blockID: blockID, title: title, subtitle: subtitle, icon: icon, tintHex: tintHex,
            group: group, granularity: granularity, sortOrder: sortOrder, limit: limit,
            sliceDestination: sliceDestination, library: library
        )
    }

    private static func resolvePlaylist(
        title: String, subtitle: String, icon: String, tintHex: String?,
        playlistID: String, limit: Int, library: MusicLibrary
    ) async -> HomeFreeformResolvedBlock {
        let playlist = library.playlist(id: playlistID)
            ?? (playlistID == MusicLibrary.likedSongsPlaylistID
                ? Playlist(id: MusicLibrary.likedSongsPlaylistID, name: String(localized: "playlist_liked_name"))
                : nil)
        let removed = library.locallyRemovedMirrorSongs(in: playlistID)
        let ids = library.songIDs(forPlaylist: playlistID).filter { !removed.contains($0) }
        let songs = await materializeSongs(ids: Array(ids.prefix(max(limit, 16))), library: library)
        let items = songs.prefix(limit).map { songCard($0, tintHex: tintHex) }
        return HomeFreeformResolvedBlock(
            headerTitle: title.isEmpty ? (playlist?.name ?? "") : title,
            headerSubtitle: subtitle, iconName: icon, tintHex: tintHex, items: items,
            playableSongIDs: Array(ids.prefix(maxPlayableQueueIDs)), totalCount: ids.count,
            builtinDestination: nil,
            viewAllSlice: playlist.map { p in
                .blockAll(HomeFreeformBlock(title: p.name, source: .playlist(playlistID: p.id, playlistName: p.name)))
            }
        )
    }

    private static func resolveSmartPlaylist(
        title: String, subtitle: String, icon: String, tintHex: String?,
        smartID: String, granularity: HomeFreeformContentGranularity, limit: Int, library: MusicLibrary
    ) async -> HomeFreeformResolvedBlock {
        guard let smart = library.smartPlaylists.first(where: { $0.id == smartID }) else {
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: subtitle, iconName: icon, tintHex: tintHex,
                items: [], playableSongIDs: [], totalCount: 0, builtinDestination: nil, viewAllSlice: nil
            )
        }
        let ids = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: PlayHistoryStore.shared)
        let slice = HomeFreeformSliceDestination.blockAll(
            HomeFreeformBlock(
                title: smart.name,
                source: .smartPlaylist(smartPlaylistID: smart.id, smartPlaylistName: smart.name, granularity: granularity)
            )
        )
        return await buildBlockFromSongIDs(
            ids, title: title.isEmpty ? smart.name : title, subtitle: subtitle, icon: icon,
            tintHex: tintHex, granularity: granularity, limit: limit, sliceDestination: slice, library: library
        )
    }

    private static func resolveFolder(
        blockID: String, title: String, subtitle: String, icon: String, tintHex: String?,
        encodedFolderID: String, granularity: HomeFreeformContentGranularity,
        sortOrder: HomeFreeformSortOrder, limit: Int,
        sliceDestination: HomeFreeformSliceDestination, library: MusicLibrary
    ) async -> HomeFreeformResolvedBlock {
        guard let nodeID = HomeFolderPinStorage.decode(encodedFolderID).first else {
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: subtitle, iconName: icon, tintHex: tintHex,
                items: [], playableSongIDs: [], totalCount: 0, builtinDestination: nil, viewAllSlice: nil
            )
        }
        var rules = [SmartPlaylistRule(field: .sourceID, op: .equals, value: nodeID.sourceID)]
        if !nodeID.normalizedRelativePath.isEmpty {
            rules.append(SmartPlaylistRule(field: .directory, op: .contains, value: nodeID.normalizedRelativePath))
        }
        let group = SmartPlaylistRuleGroup(rules: rules, combinator: .and)
        return await resolveRuleGroup(
            blockID: blockID, title: title, subtitle: subtitle, icon: icon, tintHex: tintHex,
            group: group, granularity: granularity, sortOrder: sortOrder, limit: limit,
            sliceDestination: sliceDestination, library: library
        )
    }

    private static func resolveArtist(
        title: String, subtitle: String, icon: String, tintHex: String?,
        artistID: String, artistName: String, granularity: HomeFreeformContentGranularity,
        sortOrder: HomeFreeformSortOrder, limit: Int,
        sliceDestination: HomeFreeformSliceDestination, library: MusicLibrary
    ) async -> HomeFreeformResolvedBlock {
        if let reader = PlaybackCatalogAccess.reader(for: library),
           let result = try? await reader.read({ catalog -> (ids: [String], total: Int) in
               let rows = try catalog.artistSongRowList(artistID: artistID).rowids
               let capped = Array(rows.prefix(maxPlayableQueueIDs))
               return (try catalog.songs(rowids: capped).map(\.id), rows.count)
           }), !result.ids.isEmpty {
            return await buildBlockFromSongIDs(
                result.ids, explicitTotal: result.total, title: title, subtitle: subtitle, icon: icon,
                tintHex: tintHex, granularity: granularity, limit: limit, sliceDestination: sliceDestination,
                library: library
            )
        }
        let group = SmartPlaylistRuleGroup(
            rules: [
                SmartPlaylistRule(field: .artistName, op: .contains, value: artistName),
                SmartPlaylistRule(field: .albumArtist, op: .contains, value: artistName),
            ],
            combinator: .or
        )
        let ids = await evaluateSongIDs(
            id: "freeform.artist.\(artistID)", title: artistName, group: group, sortOrder: sortOrder, library: library
        )
        return await buildBlockFromSongIDs(
            ids, title: title, subtitle: subtitle, icon: icon, tintHex: tintHex,
            granularity: granularity, limit: limit, sliceDestination: sliceDestination, library: library
        )
    }

    private static func resolveCuratedGroup(
        block: HomeFreeformBlock, title: String, icon: String,
        entries: [HomeFreeformCuratedEntry], limit: Int, library: MusicLibrary
    ) async -> HomeFreeformResolvedBlock {
        var items: [HomeFreeformCardItem] = []
        var firstPlayableIDs: [String] = []
        for entry in entries.prefix(limit) {
            if let item = await resolveCuratedEntry(entry, sortOrder: block.sortOrder, library: library) {
                if firstPlayableIDs.isEmpty, case .slice(_, let ids) = item.payload {
                    firstPlayableIDs = ids
                }
                items.append(item)
            }
        }
        let showMore = entries.count > limit ? HomeFreeformSliceDestination.blockAll(block) : nil
        return HomeFreeformResolvedBlock(
            headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
            items: items, playableSongIDs: firstPlayableIDs, totalCount: entries.count,
            builtinDestination: nil, viewAllSlice: showMore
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
            let playlist = library.playlist(id: entry.targetID)
                ?? (entry.targetID == MusicLibrary.likedSongsPlaylistID
                    ? Playlist(id: MusicLibrary.likedSongsPlaylistID, name: String(localized: "playlist_liked_name"))
                    : Playlist(id: entry.targetID, name: entry.title))
            let ids = library.songIDs(forPlaylist: playlist.id)
            let covers = await representativeCoverSongs(from: ids, limit: 4, library: library)
            let countText = LibraryCountText.songs(ids.count)
            return HomeFreeformCardItem(
                id: entry.id, title: playlist.name, subtitle: countText, badge: countText,
                tintHex: entry.tintHex, symbolName: "music.note.list", coverSongs: covers,
                payload: .playlist(playlist, songCount: ids.count)
            )

        case .smartPlaylist:
            guard let smart = library.smartPlaylists.first(where: { $0.id == entry.targetID }) else { return nil }
            let ids = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: PlayHistoryStore.shared)
            let covers = await representativeCoverSongs(from: ids, limit: 4, library: library)
            let countText = LibraryCountText.songs(ids.count)
            return HomeFreeformCardItem(
                id: entry.id, title: smart.name, subtitle: countText, badge: countText,
                tintHex: entry.tintHex, symbolName: "gearshape.2", coverSongs: covers,
                payload: .smartPlaylist(smart, songCount: ids.count)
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

    private static func resolveDynamicFeed(
        block: HomeFreeformBlock, feed: HomeFreeformDynamicFeedKind, title: String, icon: String,
        limit: Int, library: MusicLibrary, snapshot: HomeFreeformSnapshotContext,
        books: SpokenWordLibrarySnapshot?, radioStore: RadioStationsStore
    ) async -> HomeFreeformResolvedBlock {
        switch feed {
        case .recentlyPlayed:
            let recentSource: [Song]
            if !snapshot.recentSongs.isEmpty {
                recentSource = snapshot.recentSongs
            } else {
                recentSource = await materializeSongs(
                    ids: Array(library.recentPlaybackSongIDsForSync.prefix(max(limit, 24))),
                    library: library
                )
            }
            let songs = Array(recentSource.prefix(limit))
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: songs.map { songCard($0, tintHex: block.tintHex) },
                playableSongIDs: recentSource.map(\.id), totalCount: recentSource.count,
                builtinDestination: .recentlyPlayed, viewAllSlice: nil
            )

        case .recentlyAddedSongs:
            let addedSource: [Song]
            if !snapshot.recentlyAddedSongs.isEmpty {
                addedSource = snapshot.recentlyAddedSongs
            } else if let reader = PlaybackCatalogAccess.reader(for: library),
                      let fetched = try? await reader.read({ catalog -> [Song] in
                          let rows = try catalog.newestSongRowList(.visibleMusic, limit: max(limit, 30)).rowids
                          return try catalog.songs(rowids: rows)
                      }) {
                addedSource = fetched
            } else {
                addedSource = []
            }
            let songs = Array(addedSource.prefix(limit))
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: songs.map { songCard($0, tintHex: block.tintHex) },
                playableSongIDs: addedSource.map(\.id), totalCount: addedSource.count,
                builtinDestination: .recentlyAddedSongs, viewAllSlice: nil
            )

        case .recentlyAddedAlbums:
            let tiles = Array(snapshot.recentlyAddedAlbums.prefix(limit))
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: tiles.map { albumCard($0.album, artworkSong: $0.artworkSong, tintHex: block.tintHex) },
                playableSongIDs: [], totalCount: snapshot.recentlyAddedAlbums.count,
                builtinDestination: .recentlyAddedAlbums, viewAllSlice: nil
            )

        case .forYou:
            let picks = Array(snapshot.forYouResults.prefix(limit))
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: picks.map { result in
                    HomeFreeformCardItem(
                        id: "forYou:\(result.song.id)", title: result.song.title,
                        subtitle: result.song.artistName ?? String(localized: "unknown_artist"),
                        badge: nil, tintHex: block.tintHex, symbolName: "sparkles",
                        coverSongs: [result.song], payload: .song(result.song)
                    )
                },
                playableSongIDs: picks.map(\.song.id), totalCount: snapshot.forYouResults.count,
                builtinDestination: nil, viewAllSlice: nil
            )

        case .topArtists:
            let artists = Array(snapshot.topArtists.prefix(limit))
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: artists.map { artist in
                    let countText = LibraryCountText.songs(artist.songCount)
                    return HomeFreeformCardItem(
                        id: "artist:\(artist.id)", title: artist.name, subtitle: countText,
                        badge: countText, tintHex: block.tintHex, symbolName: "music.mic",
                        coverSongs: [], payload: .artist(artist)
                    )
                },
                playableSongIDs: [], totalCount: snapshot.topArtists.count,
                builtinDestination: nil, viewAllSlice: nil
            )

        case .allPlaylists:
            #if os(iOS)
            let playlistTiles = snapshot.visiblePlaylistTiles
            #else
            let playlistTiles: [HomeFreeformSnapshotContext.PlaylistTile]
            if !snapshot.playlists.isEmpty {
                playlistTiles = snapshot.playlists
            } else {
                playlistTiles = library.playlists.filter { !$0.isDeleted }.prefix(30).map { p in
                    HomeFreeformSnapshotContext.PlaylistTile(
                        playlist: p, songCount: library.songIDs(forPlaylist: p.id).count
                    )
                }
            }
            #endif
            var items: [HomeFreeformCardItem] = []
            for tile in playlistTiles.prefix(limit) {
                let ids = library.songIDs(forPlaylist: tile.playlist.id)
                let covers = await representativeCoverSongs(from: ids, limit: 4, library: library)
                let countText = LibraryCountText.songs(tile.songCount)
                items.append(HomeFreeformCardItem(
                    id: "playlist:\(tile.playlist.id)", title: tile.playlist.name,
                    subtitle: countText, badge: countText, tintHex: block.tintHex,
                    symbolName: "music.note.list", coverSongs: covers,
                    payload: .playlist(tile.playlist, songCount: tile.songCount)
                ))
            }
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: items, playableSongIDs: [], totalCount: playlistTiles.count,
                builtinDestination: .playlists, viewAllSlice: nil
            )

        case .favorites:
            var items: [HomeFreeformCardItem] = []
            if snapshot.quickEntries.isEmpty {
                let liked = Playlist(id: MusicLibrary.likedSongsPlaylistID, name: String(localized: "playlist_liked_name"))
                let ids = library.songIDs(forPlaylist: liked.id)
                let covers = await representativeCoverSongs(from: ids, limit: 4, library: library)
                let countText = LibraryCountText.songs(ids.count)
                items.append(HomeFreeformCardItem(
                    id: "playlist:\(liked.id)", title: liked.name, subtitle: countText, badge: countText,
                    tintHex: block.tintHex ?? "E63956", symbolName: "heart.fill", coverSongs: covers,
                    payload: .playlist(liked, songCount: ids.count)
                ))
            } else {
                for entry in snapshot.quickEntries.prefix(limit) {
                    switch entry {
                    case .liked(let liked):
                        let ids = library.songIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID)
                        let covers = await representativeCoverSongs(from: ids, limit: 4, library: library)
                        let countText = LibraryCountText.songs(ids.count)
                        items.append(HomeFreeformCardItem(
                            id: entry.id, title: liked.name, subtitle: countText, badge: countText,
                            tintHex: block.tintHex ?? "E63956", symbolName: "heart.fill", coverSongs: covers,
                            payload: .playlist(liked, songCount: ids.count)
                        ))
                    case .album(let album):
                        items.append(albumCard(album, artworkSong: nil, tintHex: block.tintHex))
                    case .artist(let artist):
                        items.append(HomeFreeformCardItem(
                            id: entry.id, title: artist.name, subtitle: LibraryCountText.songs(artist.songCount),
                            badge: nil, tintHex: block.tintHex, symbolName: "music.mic", coverSongs: [],
                            payload: .artist(artist)
                        ))
                    case .playlist(let tile):
                        let countText = LibraryCountText.songs(tile.songCount)
                        items.append(HomeFreeformCardItem(
                            id: entry.id, title: tile.playlist.name, subtitle: countText, badge: countText,
                            tintHex: block.tintHex, symbolName: "music.note.list", coverSongs: [],
                            payload: .playlist(tile.playlist, songCount: tile.songCount)
                        ))
                    case .book(let bookID):
                        if let bookEntry = books?.entriesByID[bookID] {
                            items.append(HomeFreeformCardItem(
                                id: entry.id, title: bookEntry.book.title,
                                subtitle: bookEntry.book.author ?? String(localized: "tab_spoken_word"),
                                badge: nil, tintHex: block.tintHex, symbolName: "book.fill",
                                coverSongs: bookEntry.coverSong.map { [$0] } ?? [],
                                payload: .audiobook(bookID: bookEntry.book.id, title: bookEntry.book.title)
                            ))
                        }
                    }
                }
            }
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: items, playableSongIDs: [], totalCount: max(items.count, snapshot.quickEntries.count),
                builtinDestination: .quickAccess, viewAllSlice: nil
            )

        case .listeningIntents:
            let service = ListeningIntentService.shared
            let shelfItems = service.row(player: AppServices.shared.playerService, limit: limit)
            var items: [HomeFreeformCardItem] = []
            for item in shelfItems {
                let intentTitle = service.title(for: item.intent)
                let countText = ListeningIntentText.songCount(item.songCount)
                let coverIDs = Array((service.availability?.coverSongIDs(for: item.intent) ?? []).prefix(4))
                let covers = await materializeSongs(ids: coverIDs, library: library)
                items.append(HomeFreeformCardItem(
                    id: "intent:\(item.id)", title: intentTitle, subtitle: countText, badge: countText,
                    tintHex: block.tintHex, symbolName: item.intent.symbolName, coverSongs: covers,
                    payload: .listeningIntent(item.intent)
                ))
            }
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: items, playableSongIDs: [], totalCount: items.count,
                builtinDestination: nil, viewAllSlice: nil
            )

        case .radioStations:
            let stations = Array(radioStore.stations.prefix(limit))
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: stations.map { station in
                    let sub = station.folderName
                        ?? station.tagNames?.first
                        ?? station.sourceName
                        ?? String(localized: "radio_title")
                    return HomeFreeformCardItem(
                        id: "radio:\(station.id)", title: station.name,
                        subtitle: sub,
                        badge: nil, tintHex: block.tintHex, symbolName: "radio.fill",
                        coverSongs: [],
                        remoteArtworkURL: station.remoteLogoURL.flatMap(URL.init(string:)),
                        payload: .radio(station)
                    )
                },
                playableSongIDs: [], totalCount: radioStore.stations.count,
                builtinDestination: .radio, viewAllSlice: nil
            )

        case .audiobooks:
            let allBooks = books?.allEntries ?? []
            let shelfEntries = Array(allBooks.prefix(limit))
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: shelfEntries.map { entry in
                    HomeFreeformCardItem(
                        id: "book:\(entry.id)", title: entry.book.title,
                        subtitle: entry.book.author ?? String(localized: "tab_spoken_word"),
                        badge: nil, tintHex: block.tintHex, symbolName: "books.vertical.fill",
                        coverSongs: entry.coverSong.map { [$0] } ?? [],
                        payload: .audiobook(bookID: entry.book.id, title: entry.book.title)
                    )
                },
                playableSongIDs: [], totalCount: allBooks.count,
                builtinDestination: .audiobooks, viewAllSlice: nil
            )

        case .podcasts:
            PodcastStore.shared.loadIfNeeded()
            let allShows = PodcastStore.shared.shows
            let shows = Array(allShows.prefix(limit))
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: shows.map { show in
                    HomeFreeformCardItem(
                        id: "podcast:\(show.id)", title: show.title,
                        subtitle: show.author ?? String(localized: "listening_space_podcast"),
                        badge: nil, tintHex: block.tintHex, symbolName: "antenna.radiowaves.left.and.right",
                        coverSongs: [], remoteArtworkURL: show.artworkURL,
                        payload: .podcastShow(showID: show.id, title: show.title, artworkURL: show.artworkURL)
                    )
                },
                playableSongIDs: [], totalCount: allShows.count,
                builtinDestination: .podcasts, viewAllSlice: nil
            )

        case .musicVideos:
            let request = MusicVideoRecommendationPolicy.Request(
                catalogRevision: library.musicVideoContentRevision,
                favoriteArtistIDs: snapshot.topArtists.map(\.id),
                recentlyPlayedIDs: Set(snapshot.recentSongs.map(\.id)),
                day: HomeHeroRecommendationPolicy.dayStamp(Date()),
                limit: limit
            )
            let picks = await HomeMusicVideoPicks.picks(for: request, library: library, now: Date()) ?? []
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: block.subtitle, iconName: icon, tintHex: block.tintHex,
                items: picks.map { songCard($0, tintHex: block.tintHex, symbol: "play.rectangle.fill") },
                playableSongIDs: picks.map(\.id), totalCount: picks.count,
                builtinDestination: .musicVideos, viewAllSlice: nil
            )
        }
    }

    // MARK: - Helpers

    private static func buildBlockFromSongIDs(
        _ matchedIDs: [String],
        explicitTotal: Int? = nil,
        title: String, subtitle: String, icon: String, tintHex: String?,
        granularity: HomeFreeformContentGranularity, limit: Int,
        sliceDestination: HomeFreeformSliceDestination, library: MusicLibrary
    ) async -> HomeFreeformResolvedBlock {
        let total = max(explicitTotal ?? matchedIDs.count, matchedIDs.count)
        let playableIDs = Array(matchedIDs.prefix(maxPlayableQueueIDs))
        guard !matchedIDs.isEmpty else {
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: subtitle, iconName: icon, tintHex: tintHex,
                items: [], playableSongIDs: [], totalCount: 0, builtinDestination: nil, viewAllSlice: sliceDestination
            )
        }

        switch granularity {
        case .songs:
            let songs = await materializeSongs(ids: Array(matchedIDs.prefix(max(limit, 16))), library: library)
            let items = songs.prefix(limit).map { songCard($0, tintHex: tintHex) }
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: subtitle, iconName: icon, tintHex: tintHex,
                items: items, playableSongIDs: playableIDs, totalCount: total,
                builtinDestination: nil, viewAllSlice: sliceDestination
            )

        case .albums:
            let probeSongs = await materializeSongs(
                ids: Array(matchedIDs.prefix(min(maxMaterializedSongs, max(limit * 4, 32)))),
                library: library
            )
            var seenAlbumIDs = Set<String>()
            var orderedAlbumIDs: [String] = []
            var coverByAlbumID: [String: Song] = [:]
            for song in probeSongs {
                guard let albumID = song.albumID, !albumID.isEmpty else { continue }
                if seenAlbumIDs.insert(albumID).inserted {
                    orderedAlbumIDs.append(albumID)
                }
                if coverByAlbumID[albumID] == nil, song.coverArtFileName != nil {
                    coverByAlbumID[albumID] = song
                }
            }
            let albums = await materializeAlbums(ids: Array(orderedAlbumIDs.prefix(limit)), library: library)
            let items = albums.map { albumCard($0, artworkSong: coverByAlbumID[$0.id], tintHex: tintHex) }
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: subtitle, iconName: icon, tintHex: tintHex,
                items: items, playableSongIDs: playableIDs, totalCount: total,
                builtinDestination: nil, viewAllSlice: sliceDestination
            )

        case .summaryCard:
            let covers = await representativeCoverSongs(from: matchedIDs, limit: 4, library: library)
            let countText = LibraryCountText.songs(total)
            let summaryItem = HomeFreeformCardItem(
                id: "summary:\(sliceDestination.id)", title: title,
                subtitle: subtitle.isEmpty ? countText : subtitle,
                badge: countText, tintHex: tintHex, symbolName: icon, coverSongs: covers,
                payload: .slice(sliceDestination, songIDs: playableIDs)
            )
            return HomeFreeformResolvedBlock(
                headerTitle: title, headerSubtitle: subtitle, iconName: icon, tintHex: tintHex,
                items: [summaryItem], playableSongIDs: playableIDs, totalCount: total,
                builtinDestination: nil, viewAllSlice: sliceDestination
            )
        }
    }

    static func materializeSongs(ids: [String], library: MusicLibrary) async -> [Song] {
        let bounded = Array(ids.prefix(maxMaterializedSongs))
        guard !bounded.isEmpty else { return [] }
        if let reader = PlaybackCatalogAccess.reader(for: library) {
            do {
                let fetched = try await reader.songs(ids: bounded, visibility: .visible)
                let byID: [String: Song] = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
                return bounded.compactMap { byID[$0] }
            } catch {}
        }
        return bounded.compactMap { library.visibleSong(id: $0) }
    }

    static func materializeAlbums(ids: [String], library: MusicLibrary) async -> [Album] {
        let bounded = Array(ids.prefix(maxMaterializedSongs))
        guard !bounded.isEmpty else { return [] }
        if let reader = PlaybackCatalogAccess.reader(for: library) {
            do {
                let fetched = try await reader.read { try $0.albums(visibleIDs: bounded) }
                let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
                return bounded.compactMap { byID[$0] }
            } catch {}
        }
        return bounded.compactMap { library.visibleAlbum(id: $0) }
    }

    private static func fetchArtist(id: String, library: MusicLibrary) async -> Artist? {
        if let reader = PlaybackCatalogAccess.reader(for: library) {
            do {
                return try await reader.read { try $0.visibleArtist(id: id) }
            } catch {}
        }
        return library.visibleArtist(id: id)
    }

    private static func fetchAlbum(id: String, library: MusicLibrary) async -> Album? {
        if let reader = PlaybackCatalogAccess.reader(for: library) {
            do {
                return try await reader.read { try $0.visibleAlbum(id: id) }
            } catch {}
        }
        return library.visibleAlbum(id: id)
    }

    static func representativeCoverSongs(from songIDs: [String], limit: Int, library: MusicLibrary) async -> [Song] {
        let candidates = await materializeSongs(ids: Array(songIDs.prefix(28)), library: library)
        var seenKeys = Set<String>()
        var picked: [Song] = []
        for song in candidates where song.coverArtFileName != nil {
            let key = song.albumID ?? song.coverArtFileName ?? song.id
            if seenKeys.insert(key).inserted {
                picked.append(song)
                if picked.count >= limit { return picked }
            }
        }
        for song in candidates where picked.count < limit && !picked.contains(where: { $0.id == song.id }) {
            picked.append(song)
        }
        return picked
    }

    static func songCard(_ song: Song, tintHex: String?, symbol: String = "music.note") -> HomeFreeformCardItem {
        let artist = song.artistName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = (artist?.isEmpty == false ? artist : nil) ?? String(localized: "unknown_artist")
        return HomeFreeformCardItem(
            id: "song:\(song.id)", title: song.title, subtitle: subtitle,
            badge: song.albumTitle, tintHex: tintHex, symbolName: symbol,
            coverSongs: [song], payload: .song(song)
        )
    }

    static func albumCard(_ album: Album, artworkSong: Song?, tintHex: String?) -> HomeFreeformCardItem {
        HomeFreeformCardItem(
            id: "album:\(album.id)", title: album.displayTitle,
            subtitle: album.artistName ?? String(localized: "unknown_artist"),
            badge: LibraryCountText.songs(album.songCount), tintHex: tintHex,
            symbolName: "square.stack", coverSongs: artworkSong.map { [$0] } ?? [],
            payload: .album(album)
        )
    }
}
#endif
