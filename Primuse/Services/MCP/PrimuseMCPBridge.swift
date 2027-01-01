import Foundation
import PrimuseKit

/// Concrete App-side implementation of `MCPBridge`.
/// Pure catalog reads run off the main actor via `LibraryCatalogReader`;
/// player and library mutations hop to `@MainActor` explicitly.
final class PrimuseMCPBridge: MCPBridge, @unchecked Sendable {
    private weak var services: AppServices?

    @MainActor
    init(services: AppServices) {
        self.services = services
    }

    func requireServices() async throws -> AppServices {
        guard let services else {
            throw MCPToolError(code: .unavailable, message: "Primuse services are unavailable.")
        }
        return services
    }

    // MARK: - Status

    func status(sections: Set<MCPStatusSection>) async throws -> MCPStatusResponse {
        let services = try await requireServices()
        let activeSections = sections.isEmpty ? Set([MCPStatusSection.playback]) : sections

        var libraryOverview: MCPLibraryOverview?
        if activeSections.contains(.library) {
            libraryOverview = await buildLibraryOverview(services: services)
        }

        return await MainActor.run {
            let playback = activeSections.contains(.playback) ? Self.playbackSnapshot(services: services) : nil
            let queue = activeSections.contains(.queue) ? Self.queueSnapshot(services: services) : nil
            let outputs = activeSections.contains(.outputs) ? Self.outputDevices(services: services) : nil
            let sources = activeSections.contains(.sources) ? Self.sourceSummaries(services: services) : nil
            let settings = activeSections.contains(.settings) ? Self.readableSettings(services: services) : nil
            return MCPStatusResponse(
                playback: playback,
                queue: queue,
                outputs: outputs,
                library: libraryOverview,
                sources: sources,
                settings: settings
            )
        }
    }

    // MARK: - Queue & Direct Playback

    func modifyQueue(_ request: MCPQueueRequest) async throws -> MCPQueueResponse {
        let services = try await requireServices()
        var warnings: [String] = []

        if let outputUDN = request.outputUDN {
            try await applyOutputSelection(outputUDN, services: services, warnings: &warnings)
        }

        switch request.action {
        case .clearUpcoming:
            let removed = await MainActor.run { () -> Int in
                let player = services.playerService
                let currentID = player.currentSong?.id
                let upcoming = player.firstCurrentRoundUpcomingEntries(limit: MCPBounds.maxMutationBatchSize)
                var count = 0
                for item in upcoming where item.entry.song.id != currentID {
                    count += player.removeQueuedSongs(withID: item.entry.song.id)
                }
                return count
            }
            let snapshot = await MainActor.run { Self.playbackSnapshot(services: services) }
            return MCPQueueResponse(
                action: .clearUpcoming,
                affectedCount: removed,
                summary: "Cleared \(removed) upcoming queue item(s).",
                playback: snapshot,
                warnings: warnings
            )

        case .remove:
            guard !request.ids.isEmpty else {
                throw MCPToolError.invalidArgument("Action 'remove' requires at least one song ID in 'ids'.")
            }
            let removed = await MainActor.run { () -> Int in
                let player = services.playerService
                return request.ids.reduce(0) { $0 + player.removeQueuedSongs(withID: $1) }
            }
            let snapshot = await MainActor.run { Self.playbackSnapshot(services: services) }
            return MCPQueueResponse(
                action: .remove,
                affectedCount: removed,
                summary: "Removed \(removed) queued item(s).",
                playback: snapshot,
                warnings: warnings
            )

        case .playNow, .playNext, .append:
            return try await enqueueOrPlay(request, services: services, warnings: warnings)
        }
    }

    private func enqueueOrPlay(
        _ request: MCPQueueRequest,
        services: AppServices,
        warnings: [String]
    ) async throws -> MCPQueueResponse {
        guard let targetType = request.targetType else {
            throw MCPToolError.invalidArgument("Missing 'target_type'.")
        }

        if request.action == .playNow,
           let special = try await playSpecialTargetIfApplicable(
               targetType: targetType,
               ids: request.ids,
               services: services,
               warnings: warnings
           ) {
            return special
        }

        var warnings = warnings
        let resolvedSongIDs = try await resolveQueueSongIDs(
            targetType: targetType,
            ids: request.ids,
            shuffled: request.shuffled ?? false,
            services: services,
            warnings: &warnings
        )
        guard !resolvedSongIDs.isEmpty else {
            throw MCPToolError.notFound(
                "No playable songs matched the requested \(targetType.rawValue) target.",
                hint: "Call search(kind='\(targetType.rawValue)') to obtain valid IDs."
            )
        }

        let startIndex = min(max(request.startIndex ?? 0, 0), resolvedSongIDs.count - 1)
        let order: LargeQueueRequestOrder = (request.shuffled == true) ? .shuffled : .asGiven

        await MainActor.run {
            if let shuffled = request.shuffled, request.action == .playNow {
                services.playerService.shuffleEnabled = shuffled
            }
        }

        switch request.action {
        case .playNow:
            await services.playerService.play(
                queueIDs: resolvedSongIDs,
                startingAt: startIndex,
                order: order,
                playableOnly: true,
                startsAtChosenSong: request.startIndex != nil,
                caller: "MCP"
            )
        case .playNext:
            _ = await services.playerService.insertNextInQueue(queueIDs: resolvedSongIDs)
        case .append:
            await services.playerService.appendToQueue(queueIDs: resolvedSongIDs)
        case .remove, .clearUpcoming:
            break
        }

        let snap = await MainActor.run { Self.playbackSnapshot(services: services) }
        return MCPQueueResponse(
            action: request.action,
            affectedCount: resolvedSongIDs.count,
            summary: "\(request.action.rawValue) applied to \(resolvedSongIDs.count) song(s).",
            playback: snap,
            warnings: warnings
        )
    }

    @MainActor
    private func playSpecialTargetIfApplicable(
        targetType: MCPQueueTargetType,
        ids: [String],
        services: AppServices,
        warnings: [String]
    ) async throws -> MCPQueueResponse? {
        let bridge = PrimuseIntentBridge.shared
        switch targetType {
        case .shuffleLibrary:
            await bridge.shuffleLibrary()
            return MCPQueueResponse(action: .playNow, affectedCount: 1, summary: "Started shuffled library playback.", playback: Self.playbackSnapshot(services: services), warnings: warnings)

        case .songRadio:
            guard let desc = await bridge.playSongRadio() else {
                throw MCPToolError.notFound("No active track to seed song radio.", hint: "Start playing a song first or choose another target_type.")
            }
            return MCPQueueResponse(action: .playNow, affectedCount: 1, summary: desc, playback: Self.playbackSnapshot(services: services), warnings: warnings)

        case .radio:
            guard let rawID = ids.first, !rawID.isEmpty else {
                throw MCPToolError.invalidArgument("target_type='radio' requires a station ID in 'ids'.")
            }
            let namespaced = rawID.hasPrefix("radio:") ? rawID : SiriMediaIdentifier.namespaced(rawID, as: "radio")
            let outcome = await bridge.playRadioStation(namespaced)
            switch outcome {
            case .playing(let name):
                return MCPQueueResponse(action: .playNow, affectedCount: 1, summary: "Playing radio station '\(name)'.", playback: Self.playbackSnapshot(services: services), warnings: warnings)
            case .connecting(let name):
                return MCPQueueResponse(action: .playNow, affectedCount: 1, summary: "Connecting to radio station '\(name)'.", playback: Self.playbackSnapshot(services: services), warnings: warnings)
            case .needsApp(let name):
                throw MCPToolError(code: .unavailable, message: "Radio station '\(name)' requires interactive confirmation in Primuse.")
            case .sourceDisabled:
                throw MCPToolError(code: .sourceUnavailable, message: "The station's music source is disabled.")
            case .notFound:
                throw MCPToolError.notFound("Radio station '\(rawID)' was not found.", hint: "Call search(kind='radio') to list available station IDs.")
            case .unavailable:
                throw MCPToolError(code: .unavailable, message: "Radio station '\(rawID)' is currently unavailable.")
            }

        case .book:
            guard let bookID = ids.first, !bookID.isEmpty else {
                throw MCPToolError.invalidArgument("target_type='book' requires a book ID in 'ids'.")
            }
            guard await bridge.resumeSpokenWordBook(bookID) else {
                throw MCPToolError.notFound("Audiobook '\(bookID)' was not found.", hint: "Call search(kind='book') to list valid book IDs.")
            }
            return MCPQueueResponse(action: .playNow, affectedCount: 1, summary: "Resumed audiobook '\(bookID)'.", playback: Self.playbackSnapshot(services: services), warnings: warnings)

        case .podcast:
            guard let episodeID = ids.first, !episodeID.isEmpty else {
                throw MCPToolError.invalidArgument("target_type='podcast' requires an episode ID in 'ids'.")
            }
            guard await bridge.playPodcastEpisode(episodeID) else {
                throw MCPToolError.notFound("Podcast episode '\(episodeID)' was not found.", hint: "Call search(kind='podcast') or fetch(kind='podcast', id=..., include=['tracks']).")
            }
            return MCPQueueResponse(action: .playNow, affectedCount: 1, summary: "Started podcast episode '\(episodeID)'.", playback: Self.playbackSnapshot(services: services), warnings: warnings)

        case .genre:
            guard let genre = ids.first, !genre.isEmpty else {
                throw MCPToolError.invalidArgument("target_type='genre' requires a genre name in 'ids'.")
            }
            guard let desc = await bridge.playGenre(genre) else {
                throw MCPToolError.notFound("No playable songs found for genre '\(genre)'.")
            }
            return MCPQueueResponse(action: .playNow, affectedCount: 1, summary: desc, playback: Self.playbackSnapshot(services: services), warnings: warnings)

        default:
            return nil
        }
    }

    // MARK: - Playback Control

    func controlPlayback(_ request: MCPPlaybackRequest) async throws -> MCPPlaybackResponse {
        let services = try await requireServices()
        var warnings: [String] = []

        if let outputUDN = request.outputUDN {
            try await applyOutputSelection(outputUDN, services: services, warnings: &warnings)
        }

        if let action = request.action {
            await performTransportAction(action, services: services)
        }

        await MainActor.run {
            let bridge = PrimuseIntentBridge.shared
            let player = services.playerService
            if let seekSeconds = request.seekSeconds {
                player.seek(to: max(0, seekSeconds))
            } else if let delta = request.seekDeltaSeconds {
                player.seek(to: max(0, player.currentTime + delta))
            }

            if let shuffle = request.shuffle {
                player.shuffleEnabled = shuffle
            }

            if let rawRepeat = request.repeatMode {
                let mode: RepeatMode
                switch rawRepeat {
                case "all": mode = .all
                case "one": mode = .one
                default: mode = .off
                }
                player.repeatBehavior = RepeatBehavior(repeatMode: mode, eachTrackStop: nil)
            }

            if let speed = request.speed {
                if bridge.setPlaybackSpeed(speed) == nil {
                    warnings.append("Playback speed cannot be changed while High-Fidelity Direct mode is active.")
                }
            }

            if let volumePercent = request.volumePercent {
                if services.playbackSettingsStore.outputMode == .highFidelity && !player.isCastingMode {
                    warnings.append("Application volume is unavailable in High-Fidelity Direct mode.")
                } else {
                    let fraction = Float(min(max(volumePercent, 0), 100)) / 100.0
                    player.setApplicationVolume(fraction, persist: true)
                }
            }

            if let minutes = request.sleepTimerMinutes {
                if minutes <= 0 {
                    player.cancelSleep()
                } else {
                    player.scheduleSleep(minutes: min(minutes, 720))
                }
            }
        }

        let snapshot = await MainActor.run { Self.playbackSnapshot(services: services) }
        return MCPPlaybackResponse(playback: snapshot, warnings: warnings)
    }

    @MainActor
    private func performTransportAction(_ action: MCPPlaybackAction, services: AppServices) async {
        let bridge = PrimuseIntentBridge.shared
        switch action {
        case .play:
            if await bridge.restorePlaybackSession() {
                bridge.setPlaying(true)
            } else {
                await bridge.shuffleLibrary()
            }
        case .pause:
            bridge.setPlaying(false)
        case .stop:
            services.playerService.stop()
        case .next:
            _ = await bridge.restorePlaybackSession()
            await bridge.next("MCP")
        case .previous:
            _ = await bridge.restorePlaybackSession()
            await bridge.previous("MCP")
        case .skipForward:
            _ = await bridge.restorePlaybackSession()
            bridge.skipForward()
        case .skipBackward:
            _ = await bridge.restorePlaybackSession()
            bridge.skipBackward()
        }
    }

    // MARK: - Shared Helpers

    func requireCatalogReader(services: AppServices) async throws -> LibraryCatalogReader {
        let reader = await MainActor.run { services.musicLibrary.readableCatalogReader }
        guard let reader else {
            throw MCPToolError.libraryNotReady()
        }
        return reader
    }

    private func applyOutputSelection(_ udn: String, services: AppServices, warnings: inout [String]) async throws {
        if udn.lowercased() == "local" {
            let isCasting = await MainActor.run { services.playerService.isCastingMode }
            if isCasting {
                await services.playerService.stopCasting()
            }
            return
        }
        let renderer = await MainActor.run { services.dlnaRenderer.discoveredRenderers[udn] }
        guard let renderer else {
            throw MCPToolError(
                code: .outputUnavailable,
                message: "DLNA renderer '\(udn)' is not currently discovered.",
                hint: "Call get_status(sections=['outputs']) to inspect available output UDNs, or pass 'local'."
            )
        }
        await services.playerService.startCasting(to: renderer)
    }

    private func resolveQueueSongIDs(
        targetType: MCPQueueTargetType,
        ids: [String],
        shuffled: Bool,
        services: AppServices,
        warnings: inout [String]
    ) async throws -> [String] {
        switch targetType {
        case .song:
            guard !ids.isEmpty else { return [] }
            let reader = try await requireCatalogReader(services: services)
            let existing = try await reader.existingSongIDs(ids)
            var valid: [String] = []
            var invalid: [String] = []
            for id in ids {
                if existing.contains(id) {
                    valid.append(id)
                } else {
                    invalid.append(id)
                }
            }
            if !invalid.isEmpty {
                let sample = invalid.prefix(5).joined(separator: ", ")
                warnings.append("Skipped \(invalid.count) unknown song ID(s): \(sample)")
            }
            return valid

        case .album:
            guard let albumID = ids.first else {
                throw MCPToolError.invalidArgument("target_type='album' requires an album ID in 'ids'.")
            }
            let reader = try await requireCatalogReader(services: services)
            return try await reader.read { catalog in
                let rowList = try catalog.albumSongRowList(albumID: albumID)
                let slice = Array(rowList.rowids.prefix(MCPBounds.maxMutationBatchSize))
                return try catalog.songs(rowids: slice).map(\.id)
            }

        case .artist:
            guard let artistID = ids.first else {
                throw MCPToolError.invalidArgument("target_type='artist' requires an artist ID in 'ids'.")
            }
            let reader = try await requireCatalogReader(services: services)
            return try await reader.read { catalog in
                let rowList = try catalog.artistSongRowList(artistID: artistID)
                let slice = Array(rowList.rowids.prefix(MCPBounds.maxMutationBatchSize))
                return try catalog.songs(rowids: slice).map(\.id)
            }

        case .playlist, .smartPlaylist:
            guard let playlistID = ids.first else {
                throw MCPToolError.invalidArgument("target_type='\(targetType.rawValue)' requires a playlist ID in 'ids'.")
            }
            let memberIDs = await services.musicLibrary.playbackMemberIDs(ofPlaylistOrSmart: playlistID, shuffled: shuffled)
            return Array((memberIDs ?? []).prefix(MCPBounds.maxMutationBatchSize))

        case .book:
            guard let bookID = ids.first else {
                throw MCPToolError.invalidArgument("target_type='book' requires a book ID in 'ids'.")
            }
            let reader = try await requireCatalogReader(services: services)
            return try await reader.read { catalog in
                let rowList = try catalog.bookRowList(bookID: bookID)
                let slice = Array(rowList.rowids.prefix(MCPBounds.maxMutationBatchSize))
                return try catalog.songs(rowids: slice).map(\.id)
            }

        case .genre, .podcast, .radio, .songRadio, .shuffleLibrary:
            throw MCPToolError.invalidArgument(
                "target_type='\(targetType.rawValue)' only supports action='play_now'.",
                hint: "Use action='play_now' for \(targetType.rawValue), or resolve specific song IDs with search first."
            )
        }
    }

    private func buildLibraryOverview(services: AppServices) async -> MCPLibraryOverview {
        let state = await MainActor.run {
            (
                reader: services.musicLibrary.readableCatalogReader,
                playlistCount: services.musicLibrary.playlists.count + services.musicLibrary.smartPlaylists.count,
                radioCount: services.radioStationsStore.stations.count
            )
        }
        guard let reader = state.reader, let counts = try? await reader.counts() else {
            return MCPLibraryOverview(
                isReady: false,
                playlists: state.playlistCount,
                radioStations: state.radioCount
            )
        }
        return MCPLibraryOverview(
            isReady: true,
            songs: counts.visibleSongCount,
            music: counts.music,
            spokenWord: counts.spokenWord,
            podcasts: counts.podcast,
            ambient: counts.ambient,
            albums: counts.albums,
            artists: counts.artists,
            genres: counts.genres,
            playlists: state.playlistCount,
            radioStations: state.radioCount
        )
    }

    @MainActor
    static func playbackSnapshot(services: AppServices) -> MCPPlaybackStateSnapshot {
        let player = services.playerService
        let settings = services.playbackSettingsStore
        let currentItem: MCPSearchItem?
        if player.isLiveRadio, let station = player.currentRadioStation {
            currentItem = MCPSearchItem(id: station.id, kind: .radio, title: station.name, subtitle: station.folderName ?? station.sourceName)
        } else if let song = player.currentSong {
            currentItem = songItem(song, library: services.musicLibrary, detailed: false)
        } else {
            currentItem = nil
        }

        let repeatStr: String
        switch player.repeatMode {
        case .off: repeatStr = "off"
        case .all: repeatStr = "all"
        case .one: repeatStr = "one"
        }

        let effectiveRate: Double
        if settings.outputMode == .highFidelity {
            effectiveRate = 1.0
        } else if player.currentBookID != nil {
            effectiveRate = Double(player.currentSpokenWordRate)
        } else {
            effectiveRate = Double(player.speedPitch.playbackRate)
        }

        let volumePercent: Int? = (settings.outputMode == .highFidelity && !player.isCastingMode)
            ? nil
            : Int((player.audioEngine.volume * 100).rounded())

        let sleepRemaining = player.sleepTimerEndDate.map { max(0, Int($0.timeIntervalSinceNow.rounded())) }

        return MCPPlaybackStateSnapshot(
            isPlaying: player.isPlaying,
            isLoading: player.isLoading,
            currentItem: currentItem,
            positionSeconds: player.currentTime,
            durationSeconds: player.duration,
            shuffle: player.shuffleEnabled,
            repeatMode: repeatStr,
            speed: effectiveRate,
            volumePercent: volumePercent,
            isLiked: player.currentSong.map { services.musicLibrary.isLiked(songID: $0.id) },
            outputMode: settings.outputMode.rawValue,
            activeOutputName: player.castingRenderer?.friendlyName ?? "Local",
            activeOutputUDN: player.castingRenderer?.udn ?? "local",
            sleepTimerRemainingSeconds: sleepRemaining
        )
    }

    @MainActor
    static func queueSnapshot(services: AppServices) -> MCPQueueSnapshot {
        let player = services.playerService
        let upcoming = player.firstCurrentRoundUpcomingEntries(limit: MCPBounds.defaultPageLimit).map {
            songItem($0.entry.song, library: services.musicLibrary, detailed: false)
        }
        return MCPQueueSnapshot(
            totalCount: player.queueEntries.count,
            currentIndex: player.queueEntries.isEmpty ? nil : player.currentIndex,
            upcoming: upcoming
        )
    }

    @MainActor
    static func outputDevices(services: AppServices) -> [MCPOutputDevice] {
        let activeUDN = services.playerService.castingRenderer?.udn
        var devices = [
            MCPOutputDevice(
                udn: "local",
                name: "Local Device",
                kind: "local",
                supportsNativeDSD: true,
                isActive: activeUDN == nil
            ),
        ]
        for renderer in services.dlnaRenderer.discoveredRenderers.values.sorted(by: { $0.friendlyName < $1.friendlyName }) {
            devices.append(
                MCPOutputDevice(
                    udn: renderer.udn,
                    name: renderer.friendlyName,
                    kind: "dlna",
                    model: renderer.modelName,
                    supportsNativeDSD: renderer.supportsNativeDSD,
                    isActive: activeUDN == renderer.udn
                )
            )
        }
        return devices
    }

    @MainActor
    static func sourceSummaries(services: AppServices) -> [MCPSourceSummary] {
        services.sourcesStore.sources
            .filter { !$0.isDeleted }
            .map { source in
                MCPSourceSummary(
                    id: source.id,
                    name: source.name,
                    type: source.type.rawValue,
                    enabled: source.isEnabled,
                    songCount: source.songCount,
                    lastScannedISO8601: source.lastScannedAt?.formatted(.iso8601)
                )
            }
    }

    @MainActor
    static func readableSettings(services: AppServices) -> [MCPSettingEntry] {
        let actionService = SettingsActionService(playback: services.playbackSettingsStore)
        return SettingsActionService.readableIDs.sorted().map { id in
            let status = actionService.status(for: id)
            return MCPSettingEntry(id: id, value: status.value, reason: status.reason)
        }
    }

    @MainActor
    static func songItem(_ song: Song, library: MusicLibrary?, detailed: Bool) -> MCPSearchItem {
        songItem(song, artistDisplayName: library?.artistDisplayName(for: song), detailed: detailed)
    }

    nonisolated static func songItem(_ song: Song, artistDisplayName: String? = nil, detailed: Bool) -> MCPSearchItem {
        let artist = artistDisplayName ?? song.artistName
        let subtitle = [artist, song.albumTitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")

        var extra: [String: MCPJSONValue]? = nil
        if detailed {
            var dict: [String: MCPJSONValue] = [
                "source_id": .string(song.sourceID),
                "format": .string(song.fileFormat.rawValue),
            ]
            if let albumID = song.albumID { dict["album_id"] = .string(albumID) }
            if let artistID = song.artistID { dict["artist_id"] = .string(artistID) }
            if let genre = song.genre { dict["genre"] = .string(genre) }
            if let year = song.year { dict["year"] = .int(Int64(year)) }
            if let sampleRate = song.sampleRate { dict["sample_rate_hz"] = .int(Int64(sampleRate)) }
            if let bitDepth = song.bitDepth { dict["bit_depth"] = .int(Int64(bitDepth)) }
            if let bitRate = song.bitRate { dict["bit_rate_kbps"] = .int(Int64(bitRate)) }
            extra = dict
        }

        return MCPSearchItem(
            id: song.id,
            kind: .song,
            title: song.title,
            subtitle: subtitle.isEmpty ? nil : subtitle,
            durationSeconds: song.duration > 0 ? song.duration : nil,
            audioBadge: formatAudioBadge(song),
            extra: extra
        )
    }

    nonisolated static func formatAudioBadge(_ song: Song) -> String {
        var parts = [song.fileFormat.rawValue.uppercased()]
        if let bitDepth = song.bitDepth, bitDepth > 0, let sampleRate = song.sampleRate, sampleRate > 0 {
            let khz = Double(sampleRate) / 1000.0
            let rateText = khz.rounded() == khz ? "\(Int(khz))kHz" : String(format: "%.1fkHz", khz)
            parts.append("\(bitDepth)-bit/\(rateText)")
        } else if let bitRate = song.bitRate, bitRate > 0 {
            parts.append("\(bitRate)kbps")
        }
        return parts.joined(separator: " ")
    }
}
