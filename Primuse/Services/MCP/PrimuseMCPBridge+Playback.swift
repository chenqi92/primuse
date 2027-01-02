#if os(macOS)
import Foundation
import PrimuseKit

/// What an MCP client may do while something it cannot see is loaded.
///
/// Apple Music playback has to be started by the user, so nothing here resumes it, moves within it
/// or sends it to another device. Pausing, stopping, volume and the sleep timer stay available:
/// being asked to be quiet must always work.
enum MCPTransportGate {
    static func touchesLoadedItem(_ request: MCPPlaybackRequest) -> Bool {
        if let action = request.action, action != .pause, action != .stop { return true }
        if request.seekSeconds != nil || request.seekDeltaSeconds != nil { return true }
        if request.shuffle != nil || request.repeatMode != nil || request.speed != nil { return true }
        return request.outputUDN.map { $0.lowercased() != "local" } ?? false
    }

    static func refusal(for request: MCPPlaybackRequest, currentItemIsShareable: Bool?) -> MCPToolError? {
        guard currentItemIsShareable == false, touchesLoadedItem(request) else { return nil }
        return .contentNotShared("The loaded item is not shared over MCP, so it cannot be played or controlled from here.")
    }

    /// The songs a skip could land on, in order. The player steps over a neighbour that is the same
    /// song again, so the one after it counts as well.
    static func refusal(forSkippingFrom current: Song?, to candidates: [Song], policy: MCPSharingPolicy) -> MCPToolError? {
        guard let first = candidates.first else { return nil }
        let mayStepOver = current.map { $0.title.caseInsensitiveCompare(first.title) == .orderedSame } ?? false
        guard candidates.prefix(mayStepOver ? 2 : 1).contains(where: { !policy.allows($0) }) else { return nil }
        return .contentNotShared("The neighbouring item in the queue is not shared over MCP, so it cannot be started from here.")
    }
}

extension PrimuseMCPBridge {
    // MARK: - Queue & Direct Playback

    func modifyQueue(_ request: MCPQueueRequest) async throws -> MCPQueueResponse {
        if request.targetType == .songRadio {
            try request.access.authorize([.history], subject: "Song radio based on recent plays")
        }
        let services = try await requireServices()
        let policy = await Self.sharingPolicy(services: services)
        let warnings: [String] = []

        // Switching output carries the loaded item along, so when that may not be sent the switch
        // waits until something else is playing.
        let currentIsShareable = await Self.currentItemIsShareable(services: services, policy: policy)
        let switchesOutputAfterwards = request.action == .playNow && currentIsShareable == false
        if let outputUDN = request.outputUDN, !switchesOutputAfterwards {
            try await applyOutputSelection(outputUDN, services: services, policy: policy)
        }

        switch request.action {
        case .clearUpcoming:
            let removed = try await MainActor.run { () throws -> Int in
                try Task.checkCancellation()
                let player = services.playerService
                let currentID = player.currentSong?.id
                let upcoming = player.firstCurrentRoundUpcomingEntries(limit: MCPBounds.maxMutationBatchSize)
                var removed = 0
                for item in upcoming where item.entry.song.id != currentID && policy.allows(item.entry.song) {
                    removed += player.removeQueuedSongs(withID: item.entry.song.id)
                }
                return removed
            }
            return await queueResponse(
                .clearUpcoming,
                count: removed,
                summary: "Cleared \(removed) upcoming queue item(s).",
                services: services,
                policy: policy,
                warnings: warnings
            )

        case .remove:
            guard !request.ids.isEmpty else {
                throw MCPToolError.invalidArgument("Action 'remove' requires at least one song ID in 'ids'.")
            }
            let removed = await MainActor.run { () -> Int in
                let player = services.playerService
                let requested = Set(request.ids)
                let withheld = Set(player.queueEntries.lazy.map(\.song)
                    .filter { requested.contains($0.id) && !policy.allows($0) }
                    .map(\.id))
                return request.ids.reduce(0) { total, id in
                    withheld.contains(id) ? total : total + player.removeQueuedSongs(withID: id)
                }
            }
            return await queueResponse(
                .remove,
                count: removed,
                summary: "Removed \(removed) queued item(s).",
                services: services,
                policy: policy,
                warnings: warnings
            )

        case .playNow, .playNext, .append:
            var response = try await enqueueOrPlay(request, services: services, policy: policy, warnings: warnings)
            if let outputUDN = request.outputUDN, switchesOutputAfterwards {
                try await applyOutputSelection(outputUDN, services: services, policy: policy)
                response.playback = await Self.playbackSnapshot(services: services, policy: policy)
            }
            return response
        }
    }

    private func queueResponse(
        _ action: MCPQueueAction,
        count: Int,
        summary: String,
        services: AppServices,
        policy: MCPSharingPolicy,
        warnings: [String]
    ) async -> MCPQueueResponse {
        MCPQueueResponse(
            action: action,
            affectedCount: count,
            summary: summary,
            playback: await Self.playbackSnapshot(services: services, policy: policy),
            warnings: warnings
        )
    }

    private func enqueueOrPlay(
        _ request: MCPQueueRequest,
        services: AppServices,
        policy: MCPSharingPolicy,
        warnings: [String]
    ) async throws -> MCPQueueResponse {
        guard let targetType = request.targetType else {
            throw MCPToolError.invalidArgument("Missing 'target_type'.")
        }

        if request.action == .playNow,
           let summary = try await playSpecialTarget(targetType, ids: request.ids, services: services, policy: policy) {
            return await queueResponse(
                .playNow, count: 1, summary: summary, services: services, policy: policy, warnings: warnings
            )
        }

        var warnings = warnings
        let resolvedSongIDs = try await resolveQueueSongIDs(
            request, targetType: targetType, services: services, policy: policy, warnings: &warnings
        )
        guard !resolvedSongIDs.isEmpty else {
            throw MCPToolError.notFound(
                "No playable songs matched the requested \(targetType.rawValue) target.",
                hint: "Call search to obtain valid IDs."
            )
        }

        let startIndex = Self.startIndex(for: request, targetType: targetType, resolvedIDs: resolvedSongIDs)
        let order: LargeQueueRequestOrder = (request.shuffled == true) ? .shuffled : .asGiven

        switch request.action {
        case .playNow:
            if let shuffled = request.shuffled {
                await MainActor.run { services.playerService.shuffleEnabled = shuffled }
            }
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

        return await queueResponse(
            request.action,
            count: resolvedSongIDs.count,
            summary: "\(request.action.rawValue) applied to \(resolvedSongIDs.count) song(s).",
            services: services,
            policy: policy,
            warnings: warnings
        )
    }

    /// `start_index` counts within what the client sent. Ids that were left out move the rest up,
    /// so for songs the index is followed to the id it pointed at.
    static func startIndex(
        for request: MCPQueueRequest,
        targetType: MCPQueueTargetType,
        resolvedIDs: [String]
    ) -> Int {
        let requested = request.startIndex ?? 0
        if targetType == .song, request.ids.indices.contains(requested),
           let position = resolvedIDs.firstIndex(of: request.ids[requested]) {
            return position
        }
        return min(max(requested, 0), max(resolvedIDs.count - 1, 0))
    }

    /// Starts the targets that are more than a list of songs and returns what was started, or nil
    /// for the others.
    @MainActor
    private func playSpecialTarget(
        _ targetType: MCPQueueTargetType,
        ids: [String],
        services: AppServices,
        policy: MCPSharingPolicy
    ) async throws -> String? {
        func requiredID(_ what: String) throws -> String {
            guard let id = ids.first, !id.isEmpty else {
                throw MCPToolError.invalidArgument("target_type='\(targetType.rawValue)' requires \(what) in 'ids'.")
            }
            return id
        }

        switch targetType {
        case .shuffleLibrary:
            try await shuffleShareableLibrary(services: services, policy: policy)
            return "Started shuffled library playback."
        case .songRadio:
            return try await playSongRadio(services: services, policy: policy)
        case .radio:
            return try await playStation(requiredID("a station ID"))
        case .book:
            return try await playBook(requiredID("a book ID"), services: services, policy: policy)
        case .podcast:
            return try await playPodcastEpisode(requiredID("an episode ID"), services: services, policy: policy)
        case .genre, .song, .album, .artist, .playlist, .smartPlaylist:
            return nil
        }
    }

    /// The whole library when all of it may be shared. Otherwise a random selection of what may:
    /// the whole-library queue is filled from the catalogue and has no way to leave a source out.
    @MainActor
    private func shuffleShareableLibrary(services: AppServices, policy: MCPSharingPolicy) async throws {
        let reader = try await requireCatalogReader(services: services)
        let disliked = services.musicLibrary.dislikedSongIDs
        let selection: [String]? = try await reader.read { catalog in
            let view = try MCPCatalogView(catalog, policy: policy)
            guard !view.sharesEverything else { return nil }
            var rowids = try catalog.rowList(LibrarySongScope(kinds: [.music], playableOnly: true)).rowids
            rowids.shuffle()
            return try view.songIDs(in: rowids, limit: MCPBounds.maxMutationBatchSize, skipping: disliked)
        }
        guard let selection else {
            await PrimuseIntentBridge.shared.shuffleLibrary()
            return
        }
        guard !selection.isEmpty else {
            throw MCPToolError.notFound("The library has no songs that can be played over MCP.")
        }
        services.playerService.shuffleEnabled = true
        await services.playerService.play(queueIDs: selection, order: .shuffled, caller: "MCP")
    }

    @MainActor
    private func playSongRadio(services: AppServices, policy: MCPSharingPolicy) async throws -> String {
        guard let seed = services.siriMusicSeedSong else {
            throw MCPToolError.notFound("No active track to seed song radio.", hint: "Start playing a song first or choose another target_type.")
        }
        guard policy.allows(seed) else {
            throw MCPToolError.contentNotShared("The loaded item is not shared over MCP, so it cannot start a song radio.")
        }
        guard let found = await SongRadioBuilder.intentQueue(from: seed, in: services.musicLibrary) else {
            throw MCPToolError.notFound("No similar songs were found for '\(seed.title)'.")
        }
        // Built anew without `late`, which would swap in a queue that has not been filtered.
        let radio = SongRadioQueue(songs: found.songs.filter { policy.allows($0) }, context: found.context)
        guard radio.songs.count > 1 else {
            throw MCPToolError.notFound("No similar songs were found for '\(seed.title)'.")
        }
        await radio.play(on: services.playerService, caller: "MCP")
        return "Started a song radio from '\(seed.title)'."
    }

    @MainActor
    private func playStation(_ rawID: String) async throws -> String {
        let namespaced = rawID.hasPrefix("radio:") ? rawID : SiriMediaIdentifier.namespaced(rawID, as: "radio")
        switch await PrimuseIntentBridge.shared.playRadioStation(namespaced) {
        case .playing(let name):
            return "Playing radio station '\(name)'."
        case .connecting(let name):
            return "Connecting to radio station '\(name)'."
        case .needsApp(let name):
            throw MCPToolError(code: .unavailable, message: "Radio station '\(name)' requires interactive confirmation in Primuse.")
        case .sourceDisabled:
            throw MCPToolError(code: .sourceUnavailable, message: "The station's music source is disabled.")
        case .notFound:
            throw MCPToolError.notFound("Radio station '\(rawID)' was not found.", hint: "Call search(kind='radio') to list available station IDs.")
        case .unavailable:
            throw MCPToolError(code: .unavailable, message: "Radio station '\(rawID)' is currently unavailable.")
        }
    }

    @MainActor
    private func playBook(_ bookID: String, services: AppServices, policy: MCPSharingPolicy) async throws -> String {
        let reader = try await requireCatalogReader(services: services)
        let title = try await reader.read { catalog in
            try Self.sharedBook(id: bookID, in: MCPCatalogView(catalog, policy: policy))
                .map { SpokenWordNaming.title(of: $0) }
        }
        guard let title, await PrimuseIntentBridge.shared.resumeSpokenWordBook(bookID) else {
            throw MCPToolError.notFound("Audiobook '\(bookID)' was not found.", hint: "Call search(kind='book') to list valid book IDs.")
        }
        return "Resumed audiobook '\(title)'."
    }

    @MainActor
    private func playPodcastEpisode(
        _ episodeID: String,
        services: AppServices,
        policy: MCPSharingPolicy
    ) async throws -> String {
        let notFound = MCPToolError.notFound(
            "Podcast episode '\(episodeID)' was not found.",
            hint: "Call search(kind='podcast') or fetch(kind='podcast', id=..., include=['tracks'])."
        )
        // Any other id is looked up as a library song, which could be one MCP may not start.
        if !PodcastIdentity.isEpisodeID(episodeID) {
            let reader = try await requireCatalogReader(services: services)
            let shareable = try await reader.read { catalog in
                try !MCPCatalogView(catalog, policy: policy).shareableIDs([episodeID]).isEmpty
            }
            guard shareable else { throw notFound }
        }
        guard await PrimuseIntentBridge.shared.playPodcastEpisode(episodeID) else { throw notFound }
        return "Started podcast episode '\(episodeID)'."
    }

    // MARK: - Playback Control

    func controlPlayback(_ request: MCPPlaybackRequest) async throws -> MCPPlaybackResponse {
        let services = try await requireServices()
        let policy = await Self.sharingPolicy(services: services)

        // What was retained from last time is only known once it is loaded, and it can be something
        // MCP may not touch: load it before deciding.
        var hasSession = true
        if let action = request.action, action != .pause, action != .stop {
            hasSession = await PrimuseIntentBridge.shared.restorePlaybackSession()
        }
        let currentIsShareable = await Self.currentItemIsShareable(services: services, policy: policy)
        if let refusal = MCPTransportGate.refusal(for: request, currentItemIsShareable: currentIsShareable) {
            throw refusal
        }

        if let outputUDN = request.outputUDN {
            try await applyOutputSelection(outputUDN, services: services, policy: policy)
        }

        if let action = request.action {
            try await performTransportAction(action, hasSession: hasSession, services: services, policy: policy)
        }

        let warnings = await Self.applyPlaybackSettings(request, services: services)
        let snapshot = await Self.playbackSnapshot(services: services, policy: policy)
        return MCPPlaybackResponse(playback: snapshot, warnings: warnings)
    }

    /// Applies everything but the transport action and returns what could not be applied.
    @MainActor
    private static func applyPlaybackSettings(_ request: MCPPlaybackRequest, services: AppServices) -> [String] {
        let bridge = PrimuseIntentBridge.shared
        let player = services.playerService
        var warnings: [String] = []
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
        return warnings
    }

    @MainActor
    private func performTransportAction(
        _ action: MCPPlaybackAction,
        hasSession: Bool,
        services: AppServices,
        policy: MCPSharingPolicy
    ) async throws {
        let bridge = PrimuseIntentBridge.shared
        switch action {
        case .play:
            if hasSession {
                bridge.setPlaying(true)
            } else {
                try await shuffleShareableLibrary(services: services, policy: policy)
            }
        case .pause:
            bridge.setPlaying(false)
        case .stop:
            services.playerService.stop()
        case .next, .previous:
            let isNext = action == .next
            let player = services.playerService
            let candidates = Self.skipCandidates(isNext: isNext, player: player)
            if let refusal = MCPTransportGate.refusal(
                forSkippingFrom: player.currentSong, to: candidates, policy: policy
            ) {
                throw refusal
            }
            if isNext {
                await bridge.next("MCP")
            } else {
                await bridge.previous("MCP")
            }
            // The player can still end up elsewhere, by extending a finished shuffle for example.
            if Self.currentItemIsShareable(services: services, policy: policy) == false {
                bridge.setPlaying(false)
                throw MCPToolError.contentNotShared("The skip reached an item that is not shared over MCP, so playback was paused.")
            }
        case .skipForward:
            bridge.skipForward()
        case .skipBackward:
            bridge.skipBackward()
        }
    }

    /// Mirrors how the player picks a neighbour for a skip the listener asked for.
    @MainActor
    private static func skipCandidates(isNext: Bool, player: AudioPlayerService) -> [Song] {
        guard !player.isLiveRadio else { return [] }
        let targets: [AudioPlayerService.QueueTraversalTarget]
        if isNext {
            let count = player.queueEntries.count
            targets = player.upcomingQueueTraversalTargets(
                maximumCount: 2,
                respectsRepeatOne: count == 1,
                wrapsAtEnd: count > 1 || player.repeatMode == .all
            )
        } else {
            targets = player.previousQueueTraversalTarget().map { [$0] } ?? []
        }
        return targets.compactMap { target in
            player.queueEntries.indices.contains(target.queueIndex) ? player.queueEntries[target.queueIndex].song : nil
        }
    }

    private func applyOutputSelection(_ udn: String, services: AppServices, policy: MCPSharingPolicy) async throws {
        if udn.lowercased() == "local" {
            let isCasting = await MainActor.run { services.playerService.isCastingMode }
            if isCasting {
                await services.playerService.stopCasting()
            }
            return
        }
        if await Self.currentItemIsShareable(services: services, policy: policy) == false {
            throw MCPToolError.contentNotShared("The loaded item is not shared over MCP, so it cannot be sent to another device from here.")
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

    // MARK: - Targets

    /// Song ids for a target, at most `MCPBounds.maxMutationBatchSize`, with everything that may
    /// not be shared left out. Each id is checked against the catalogue even for a list that was
    /// already filtered: an id whose source is unknown is never played.
    private func resolveQueueSongIDs(
        _ request: MCPQueueRequest,
        targetType: MCPQueueTargetType,
        services: AppServices,
        policy: MCPSharingPolicy,
        warnings: inout [String]
    ) async throws -> [String] {
        let limit = MCPBounds.maxMutationBatchSize
        func requiredID() throws -> String {
            guard let id = request.ids.first, !id.isEmpty else {
                throw MCPToolError.invalidArgument("target_type='\(targetType.rawValue)' requires an ID in 'ids'.")
            }
            return id
        }

        switch targetType {
        case .song:
            guard !request.ids.isEmpty else { return [] }
            let reader = try await requireCatalogReader(services: services)
            let valid = try await reader.read { catalog in
                try MCPCatalogView(catalog, policy: policy).shareableIDs(request.ids, limit: limit)
            }
            let known = Set(valid)
            let invalid = request.ids.filter { !known.contains($0) }
            if !invalid.isEmpty {
                let sample = invalid.prefix(5).joined(separator: ", ")
                warnings.append("Skipped \(invalid.count) unknown song ID(s): \(sample)")
            }
            return valid

        case .playlist, .smartPlaylist:
            let playlist = try await sharedPlaylist(
                id: requiredID(), services: services, scope: request.access, shuffled: request.shuffled ?? false
            )
            var members = playlist.memberIDs
            if request.shuffled == true { members.shuffle() }
            let reader = try await requireCatalogReader(services: services)
            return try await reader.read { [members] catalog in
                try MCPCatalogView(catalog, policy: policy).shareableIDs(members, limit: limit)
            }

        case .album, .artist, .book, .genre:
            let id = try requiredID()
            if targetType == .genre, request.action != .playNow {
                throw Self.playNowOnly(targetType)
            }
            let shuffled = request.shuffled == true
            let reader = try await requireCatalogReader(services: services)
            return try await reader.read { catalog in
                let view = try MCPCatalogView(catalog, policy: policy)
                var rowids: ContiguousArray<Int32>
                switch targetType {
                case .album:
                    rowids = try catalog.albumSongRowList(albumID: id).rowids
                case .artist:
                    rowids = try catalog.artistSongRowList(artistID: id).rowids
                case .genre:
                    rowids = try Self.genreRowids(named: id, in: catalog)
                default:
                    guard try Self.sharedBook(id: id, in: view) != nil else { return [] }
                    rowids = try catalog.bookRowList(bookID: id).rowids
                }
                // Before the limit is applied, so a long list is not reduced to its beginning.
                if shuffled, rowids.count > limit { rowids.shuffle() }
                return try view.songIDs(in: rowids, limit: limit)
            }

        case .podcast, .radio, .songRadio, .shuffleLibrary:
            throw Self.playNowOnly(targetType)
        }
    }

    private static func playNowOnly(_ targetType: MCPQueueTargetType) -> MCPToolError {
        MCPToolError.invalidArgument(
            "target_type='\(targetType.rawValue)' only supports action='play_now'.",
            hint: "Use action='play_now' for \(targetType.rawValue), or resolve specific song IDs with search first."
        )
    }

    /// The visible music of the genre called `name`, matched whole before in part.
    static func genreRowids(named name: String, in catalog: LibraryCatalog) throws -> ContiguousArray<Int32> {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return [] }
        let genres = try catalog.genres()
        let match = genres.first {
            $0.id == wanted || $0.name.localizedCaseInsensitiveCompare(wanted) == .orderedSame
        } ?? genres.first { $0.name.localizedCaseInsensitiveContains(wanted) }
        guard let match else { return [] }
        return try catalog.genreSongRowList(genreID: match.id).rowids
    }
}
#endif
