#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    @discardableResult
    func play(playlist: TVPlaylist) -> Bool {
        let ids = playlistTrackIDs(playlist)
        let excluded = playlist.id == MusicLibrary.dislikedSongsPlaylistID ? [] : library.dislikedSongIDs
        return playResolvedQueue(songIDs: ids.skippingDisliked(excluded), shuffled: shuffleEnabled, playlistID: playlist.id)
    }

    /// Only an explicit playlist or a book on the shelf owns a progress cursor.
    func prepareSongloftQueue(_ ids: [String], playlistID: String?, shuffled: Bool, selected: String?,
                              book: Bool, resumeBook: Bool) -> Bool {
        if songloftSession.active { saveSongloft(force: true) } else { playlistResumeSave(force: true, complete: false) }
        playlistResume.begin(playlistID: playlistID)
        let ticket = songloftSession.reset()
        songloftSinglePlay = false
        songloftStart = nil
        guard let first = ids.first else { return false }
        let mirror = SongloftPlaybackContext.mirror(playlistID)
        guard mirror != nil || book else { return false }
        let raw = library.song(id: first)
        let bookID = raw.flatMap(SongloftAudiobookIndex.bookID)
        guard let (sourceID, playlist) = mirror ?? bookID.map({ (raw?.sourceID ?? "", $0) }),
              let source = source(id: sourceID), source.type == .songloft else { return false }
        // Songloft 的歌单进度存在服务端，本机的「听到哪了」不再另记。
        playlistResume.begin(playlistID: nil)
        let scope = MusicSourceSecurityRevision.scopedFingerprint(for: source)
        Task { @MainActor [weak self] in
            guard let self else { return }
            var start: SongloftPlaybackSession.Start?
            if let connector = try? await songloftConnector(source: source, scope: scope) {
                start = await songloftSession.open(ticket, access: connector, source: sourceID,
                                                   playlist: playlist, scope: scope)
            }
            guard songloftSession.current(ticket), let current = self.source(id: sourceID),
                  current.isEnabled, !current.isDeleted, MusicSourceSecurityRevision.scopedFingerprint(for: current) == scope else { return }
            var target = selected
            var random = shuffled
            if !shuffled && (selected == nil || resumeBook), let start {
                songloftSinglePlay = start.mode == "singlePlay"
                switch start.mode ?? (bookID != nil ? "order" : "") {
                case "random": random = true; repeatMode = .off
                case "loop": repeatMode = .all
                case "single": repeatMode = .one
                case "order", "singlePlay": repeatMode = .off
                default: break
                }
                if let id = start.songID, ids.contains(id) {
                    target = id
                    songloftStart = (id, start.seconds)
                } else if start.restartFromBeginning {
                    target = first
                    songloftStart = (first, 0)
                }
            } else if let selected, start != nil, !book {
                songloftStart = (selected, 0)
            }
            _ = playResolvedQueue(songIDs: ids, shuffled: random, startingAt: target, preparedSongloft: true)
        }
        return true
    }

    func selectSongloftItem(_ id: String, requested: Double) -> Double {
        let requested = playlistResumeSelect(id, requested: requested)
        guard songloftSession.active else { return requested }
        songloftSession.select(library.song(id: id))
        defer { songloftStart = nil }
        guard let start = songloftStart, start.songID == id, requested <= 0 else { return requested }
        if start.position == 0, pendingSpokenWordStartOverride == nil {
            pendingSpokenWordStartOverride = (id, 0)
        }
        return start.position
    }

    func saveSongloft(force: Bool, complete: Bool = false) {
        playlistResumeSave(force: force, complete: complete)
        guard songloftSession.active, hasNowPlaying, !isLiveRadio, songloftStart == nil,
              engine.status != .loading, currentPlaybackRange == nil,
              !currentItemIsSpokenWord || spokenWordPositionArmed || complete else { return }
        let mode = shuffleEnabled ? "random" : repeatMode == .one ? "single" : repeatMode == .all ? "loop" :
            songloftSinglePlay ? "singlePlay" : "order"
        songloftSession.save(songID: nowPlaying.songID, seconds: complete ? duration : currentTime,
                             mode: mode, force: force, completed: complete)
    }
}
#endif
