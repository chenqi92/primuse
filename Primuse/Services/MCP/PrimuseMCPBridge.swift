#if os(macOS)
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
        let policy = await Self.sharingPolicy(services: services)

        let libraryOverview: MCPLibraryOverview?
        if activeSections.contains(.library) {
            libraryOverview = await buildLibraryOverview(services: services, policy: policy)
        } else {
            libraryOverview = nil
        }

        return await MainActor.run {
            let playback = activeSections.contains(.playback) ? Self.playbackSnapshot(services: services, policy: policy) : nil
            let queue = activeSections.contains(.queue) ? Self.queueSnapshot(services: services, policy: policy) : nil
            let outputs = activeSections.contains(.outputs) ? Self.outputDevices(services: services) : nil
            let sources = activeSections.contains(.sources) ? Self.sourceSummaries(services.sourcesStore.sources, policy: policy) : nil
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

    // MARK: - Shared Helpers

    func requireCatalogReader(services: AppServices) async throws -> LibraryCatalogReader {
        let reader = await MainActor.run { services.musicLibrary.readableCatalogReader }
        guard let reader else {
            throw MCPToolError.libraryNotReady()
        }
        return reader
    }

    private func buildLibraryOverview(services: AppServices, policy: MCPSharingPolicy) async -> MCPLibraryOverview {
        let state = await MainActor.run {
            let access = MCPPlaylistAccess.live
            let library = services.musicLibrary
            return (
                reader: library.readableCatalogReader,
                playlistCount: access.playlists(in: library).count + access.smartPlaylists(in: library).count,
                radioCount: services.radioStationsStore.stations.count
            )
        }
        // When the excluded part cannot be worked out, no totals are given rather than wrong ones.
        guard let reader = state.reader,
              let overview = try? await Self.libraryOverview(reader: reader, policy: policy) else {
            return MCPLibraryOverview(
                isReady: false,
                playlists: state.playlistCount,
                radioStations: state.radioCount
            )
        }
        var complete = overview
        complete.playlists = state.playlistCount
        complete.radioStations = state.radioCount
        return complete
    }

    /// Catalogue totals without excluded content. Playlists and stations are not in the catalogue.
    static func libraryOverview(
        reader: LibraryCatalogReader,
        policy: MCPSharingPolicy
    ) async throws -> MCPLibraryOverview {
        let counts = try await reader.counts()
        let overview = MCPLibraryOverview(
            isReady: true,
            songs: counts.visibleSongCount,
            music: counts.music,
            spokenWord: counts.spokenWord,
            podcasts: counts.podcast,
            ambient: counts.ambient,
            albums: counts.albums,
            artists: counts.artists,
            genres: counts.genres
        )
        return try await reader.read { catalog in
            let view = try MCPCatalogView(catalog, policy: policy)
            guard !view.sharesEverything else { return overview }
            var shared = overview
            shared.songs = try max(0, overview.songs - view.excludedCount())
            shared.music = try max(0, overview.music - view.excludedCount(kinds: [.music]))
            shared.spokenWord = try max(0, overview.spokenWord - view.excludedCount(kinds: [.spokenWord, .podcast]))
            shared.podcasts = try max(0, overview.podcasts - view.excludedCount(kinds: [.podcast]))
            shared.ambient = try max(0, overview.ambient - view.excludedCount(kinds: [.ambient]))
            shared.albums = try view.albumKeys(catalog.albumKeys(visibleOnly: true).keys).shared.count
            shared.artists = try view.artistKeys(catalog.artistKeys(visibleOnly: true).keys).shared.count
            // Telling which genres only excluded songs have would mean reading every genre's songs.
            shared.genres = nil
            return shared
        }
    }

    @MainActor
    static func playbackSnapshot(services: AppServices, policy: MCPSharingPolicy) -> MCPPlaybackStateSnapshot {
        let player = services.playerService
        let settings = services.playbackSettingsStore
        // Position and length are left out too: together they can identify a song.
        let isWithheld = currentItemIsShareable(services: services, policy: policy) == false
        let currentItem: MCPSearchItem?
        if isWithheld {
            currentItem = nil
        } else if player.isLiveRadio, let station = player.currentRadioStation {
            currentItem = MCPSearchItem(id: station.id, kind: .radio, title: station.name, subtitle: station.sourceName)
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
            positionSeconds: isWithheld ? 0 : player.currentTime,
            durationSeconds: isWithheld ? 0 : player.duration,
            shuffle: player.shuffleEnabled,
            repeatMode: repeatStr,
            speed: effectiveRate,
            volumePercent: volumePercent,
            isLiked: isWithheld ? nil : player.currentSong.map { services.musicLibrary.isLiked(songID: $0.id) },
            outputMode: settings.outputMode.rawValue,
            activeOutputName: player.castingRenderer?.friendlyName ?? "Local",
            activeOutputUDN: player.castingRenderer?.udn ?? "local",
            sleepTimerRemainingSeconds: sleepRemaining,
            contentNotice: isWithheld ? withheldItemNotice : nil
        )
    }

    /// The queue without excluded entries; totals and the current position count only what is left.
    @MainActor
    static func queueSnapshot(services: AppServices, policy: MCPSharingPolicy) -> MCPQueueSnapshot {
        let player = services.playerService
        let position = queuePosition(
            sourceIDs: player.queueEntries.lazy.map(\.song.sourceID),
            currentIndex: player.currentIndex,
            policy: policy
        )
        let upcoming = player.firstCurrentRoundUpcomingEntries(limit: MCPBounds.maxMutationBatchSize)
            .lazy
            .map(\.entry.song)
            .filter { policy.allows($0) }
            .prefix(MCPBounds.defaultPageLimit)
            .map { songItem($0, library: services.musicLibrary, detailed: false) }
        return MCPQueueSnapshot(
            totalCount: position.total,
            currentIndex: position.current,
            upcoming: Array(upcoming)
        )
    }

    /// How many queued songs may be shared, and where the current one is among them (nil when it
    /// may not be shared itself).
    nonisolated static func queuePosition(
        sourceIDs: some Sequence<String>,
        currentIndex: Int,
        policy: MCPSharingPolicy
    ) -> (total: Int, current: Int?) {
        var total = 0
        var current: Int?
        for (index, sourceID) in sourceIDs.enumerated() where policy.allows(sourceID: sourceID) {
            if index == currentIndex { current = total }
            total += 1
        }
        return (total, current)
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

    nonisolated static func sourceSummaries(_ sources: [MusicSource], policy: MCPSharingPolicy) -> [MCPSourceSummary] {
        sources
            .filter { !$0.isDeleted && policy.allows(sourceID: $0.id) }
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
#endif
