import Foundation
import PrimuseKit

extension RoutedSongloftConnector: SongloftProgressAccess {
    func playlistProgress(id: Int64) async throws -> SongloftProgress {
        try await routing.withRead { connector in
            guard let provider = connector as? any SongloftProgressAccess else { throw SongloftServiceError.invalidResponse }
            return try await provider.playlistProgress(id: id)
        }
    }

    func setPlaylistProgress(id: Int64, update: SongloftProgressWrite) async throws -> SongloftProgress {
        try await routing.withMutation { connector in
            guard let provider = connector as? any SongloftProgressAccess else { throw SongloftServiceError.invalidResponse }
            return try await provider.setPlaylistProgress(id: id, update: update)
        }
    }

    func clearPlaylistProgress(id: Int64) async throws {
        try await routing.withMutation { connector in
            guard let provider = connector as? any SongloftProgressAccess else { throw SongloftServiceError.invalidResponse }
            try await provider.clearPlaylistProgress(id: id)
        }
    }
}

extension AudioPlayerService {
    /// An explicit playlist takes precedence over the book an item belongs to on the shelf.
    func prepareSongloftStart(
        item: RecentPlaybackItem?, first: Song?, firstID: String? = nil, resume: Bool, shuffled: Bool,
        indexOf: (String) -> Int?
    ) async -> (index: Int?, cancelled: Bool) {
        playlistResumeRequestStarted(item)
        let session = songloftSession
        if session.active { saveSongloft(force: true) }
        let ticket = session.reset()
        songloftStart = nil
        songloftInitialMode = nil
        let mirror = SongloftPlaybackContext.mirror(item?.kind == .playlist ? item?.entityID : nil)
        let book = first.flatMap(SongloftAudiobookIndex.bookID)
        guard let (sourceID, playlist) = mirror ?? (item == nil ? book.map { (first?.sourceID ?? "", $0) } : nil),
              let manager = sourceManager, !manager.isSourceManuallyOffline(sourceID),
              let source = await manager.source(withID: sourceID), source.type == .songloft,
              source.isEnabled, !source.isDeleted,
              let provider = manager.connector(for: source) as? any SongloftProgressAccess else {
            return (nil, !session.current(ticket))
        }
        let scope = MusicSourceSecurityRevision.scopedFingerprint(for: source)
        let start = await session.open(ticket, access: provider, source: sourceID, playlist: playlist, scope: scope)
        guard await manager.sourceScopeIsCurrent(sourceID: sourceID, expectedScope: scope),
              session.current(ticket) else { return (nil, true) }
        if session.active { playlistResumeYieldsToSongloft() }
        guard let start else { return (nil, false) }
        if !shuffled, resume {
            songloftInitialMode = start.mode
            if let id = start.songID, let index = indexOf(id) {
                songloftStart = (id, start.seconds)
                return (index, false)
            }
        }
        if resume, start.restartFromBeginning {
            songloftStart = (nil, 0)
            return (0, false)
        }
        if let id = first?.id ?? firstID, !resume, pendingSpokenWordSeekOverride?.songID != id {
            songloftStart = (id, 0)
        }
        return (nil, false)
    }

    func songloftQueueInstalled(_ song: Song, recentItem: RecentPlaybackItem?) {
        playlistResumeQueueInstalled(song, recentItem: recentItem)
        guard songloftSession.active else { return }
        songloftSession.select(song)
        guard songloftSession.active else { return }
        // Install after the local music/book defaults, without overwriting the listener's stored defaults.
        if let mode = songloftInitialMode, ["random", "loop", "single", "order", "singlePlay"].contains(mode) {
            songloftInitialMode = nil
            let applying = isApplyingListeningPlayMode
            isApplyingListeningPlayMode = true
            repeatBehavior = RepeatBehavior(
                repeatMode: mode == "loop" ? .all : mode == "single" ? .one : .off,
                eachTrackStop: mode == "singlePlay" ? .stay : nil
            )
            shuffleEnabled = mode == "random"
            isApplyingListeningPlayMode = applying
        }
        guard let start = songloftStart, start.songID == song.id || start.songID == nil else {
            songloftStart = nil
            return
        }
        songloftStart = (song.id, start.position)
        if currentSong?.id == song.id, isPlaying, !isLoading {
            songloftStart = nil
            if abs(currentTime - start.position) > 0.25 { seek(to: start.position) }
        } else if SongloftAudiobookIndex.bookID(song) != nil {
            pendingSpokenWordSeekOverride = (song.id, start.position)
        }
    }

    func songloftTick() {
        playlistResumeTick()
        guard songloftSession.active, let song = currentSong, isPlaying, !isLoading else { return }
        if let start = songloftStart, start.songID == song.id {
            songloftStart = nil
            if !currentItemIsSpokenWord, currentTime < 2, start.position > currentTime + 0.25,
               duration <= 0 || start.position < duration {
                seek(to: start.position)
                return
            }
        }
        saveSongloft(force: false)
    }

    func saveSongloft(force: Bool, ended: Bool = false) {
        playlistResumeSave(force: force, ended: ended)
        guard songloftSession.active, let song = currentSong,
              sourceManager?.isSourceManuallyOffline(song.sourceID) != true, songloftStart == nil || ended,
              !isLoading, pendingSpokenWordResumeSongID == nil || ended,
              song.appliedPlaybackRange == nil, !isLiveRadio else { return }
        let mode = eachTrackStop == .stay ? "singlePlay" :
            shuffleEnabled ? "random" : repeatMode == .all ? "loop" : repeatMode == .one ? "single" : "order"
        let complete = ended && currentIndex == queueEntries.count - 1 && queueContinuation == nil && repeatMode == .off
        songloftSession.save(songID: song.id, seconds: ended && duration > 0 ? duration : currentTime,
                             mode: mode, force: force, completed: complete,
                             every: AppBackgroundFlag.flag.isSet
                                 ? SongloftPlaybackSession.backgroundSaveInterval : SongloftPlaybackSession.saveInterval)
    }
}
